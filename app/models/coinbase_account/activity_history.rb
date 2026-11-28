require "bigdecimal"
require "digest"
require "json"
require "time"

# One signed quantity per source event. Cash settlement evidence, reference
# valuation and acquisition cost are intentionally independent facts.
class CoinbaseAccount::ActivityHistory
  class Invalid < StandardError; end
  TRANSACTION_HISTORY_SCOPE = "coinbase_v2_wallet_transactions".freeze
  ROSTER_KEY = "admitted_source_roster_v1".freeze
  OBSERVED_ROSTER_SCOPE = "observed_wallets".freeze
  ADMITTED_ROSTER_SCOPE = "admitted_wallets".freeze
  IDENTITY_PATTERN = /\A[A-Za-z0-9_-]{1,128}\z/

  INTERNAL_TYPES = %w[staking_transfer unstaking_transfer retail_eth2_deprecation].freeze
  REWARD_TYPES = %w[staking_reward interest].freeze
  NETWORK_FEE_TYPES = %w[send receive].freeze
  LABELS = { "buy" => "Buy", "sell" => "Sell", "trade" => "Exchange", "send" => "Transfer",
             "receive" => "Transfer", "staking_reward" => "Interest", "interest" => "Interest",
             "tx" => "Other", "staking_transfer" => "Transfer", "unstaking_transfer" => "Transfer",
             "retail_eth2_deprecation" => "Transfer", "advanced_trade_fill" => "Exchange" }.freeze

  Event = Struct.new(:row, :wallet_id, :id, :legacy, :type, :time, :qty, :currency, :label, :price,
    :amount, :fee, :fee_status, :acquisition_cost, :basis_reason, :pair, :verified_settlement, keyword_init: true) do
    def date = time.getutc.to_date
    def order_id
      return id if legacy
      return row.dig(type, "order_id") if type == "advanced_trade_fill"
      row.dig(type, "id") || row.dig("linked_legacy_order", "id")
    end
    def transaction_id = legacy ? row.dig("transaction", "id") : id
    def reward? = REWARD_TYPES.include?(type)

    # Net rewards dilute paid principal without adding capital. Zero here is
    # not an original or tax cost; acquisition_cost stays unknown (nil).
    def economic_acquisition_cost = reward? ? 0.to_d : acquisition_cost

    def external_ids(primary)
      self.class.external_ids_for(primary, wallet_id, transaction_id, type, order_id)
    end

    def transaction_identity
      [ wallet_id, transaction_id ] if transaction_id
    end

    def self.external_ids_for(primary, wallet_id, transaction_id, type, order_id)
      ids = []
      if transaction_id
        key = wallet_id == primary ? transaction_id : "#{wallet_id}:#{transaction_id}"
        ids << "coinbase_txn_#{key}"
      end
      ids << "coinbase_#{type}_#{order_id}" if %w[buy sell].include?(type) && order_id
      ids
    end
  end

  attr_reader :events, :wallets, :fetched_at, :roster_scope, :completed_transaction_identities

  def initialize(payload, primary:, asset:, currency:)
    # The old flag is retained as a reader for closed/offline snapshots.
    @complete = if payload.key?("history_scope")
      payload["history_scope"] == TRANSACTION_HISTORY_SCOPE && payload["transactions_complete"] == true
    else
      payload["history_complete"] == true
    end
    @fetched_at = payload["fetched_at"]
    @settlement_fx_evidence = payload["verified_settlement_fx_v1"].deep_dup
    @primary, @asset, @currency = primary, asset, currency
    @wallets = array(payload, "source_wallets").to_h do |wallet|
      id = identity(wallet.fetch("id"))
      code = wallet.dig("balance", "currency") || wallet.dig("currency", "code")
      unless code == asset || (asset == "ETH" && code == "ETH2")
        raise Invalid, "Coinbase source wallet currency does not match the linked asset"
      end
      [ id, [ code, self.class.decimal(wallet.dig("balance", "amount")) ] ]
    end
    if complete? && (!wallets.key?(primary) || wallets.size != array(payload, "source_wallets").size)
      raise Invalid, "Missing or duplicate Coinbase source wallet"
    end
    @roster_scope = payload.fetch("roster_scope", OBSERVED_ROSTER_SCOPE)
    if payload.key?(ROSTER_KEY) || roster_scope == ADMITTED_ROSTER_SCOPE
      expected = self.class.roster_pin(primary:, asset:, members: wallets.transform_values(&:first))
      unless complete? && roster_scope == ADMITTED_ROSTER_SCOPE && payload[ROSTER_KEY] == expected
        raise Invalid, "Coinbase history does not match its admitted source roster"
      end
    elsif roster_scope != OBSERVED_ROSTER_SCOPE
      raise Invalid, "Invalid Coinbase source roster scope"
    end

    modern = array(payload, "transactions").filter_map { |row| normalize(row) }
    modern = modern.group_by { |event| [ event.wallet_id, event.id ] }.values.map do |group|
      raise Invalid, "Conflicting Coinbase rows for one source identity" unless group.map(&:row).uniq.one?
      group.first
    end
    # A complete refresh is authoritative even when empty. Optional legacy
    # order aliases do not attest that a wallet transaction is still completed.
    @completed_transaction_identities = modern.to_set(&:transaction_identity).freeze if complete?
    aliases = modern.flat_map { |event| event.external_ids(primary).map { |id| [ id, event ] } }.group_by(&:first)
    raise Invalid, "Ambiguous Coinbase order identity" if aliases.values.any? { |matches| matches.size > 1 }

    legacy = %w[buy sell].flat_map do |type|
      array(payload, "#{type}s").filter_map { |row| normalize(row, legacy_type: type) }
    end
    legacy.each do |event|
      matches = event.external_ids(primary).filter_map { |id| aliases[id]&.first&.last }.uniq
      next if matches.empty?
      unless matches.one? && matches.first.wallet_id == event.wallet_id && matches.first.type == event.type && matches.first.qty == event.qty &&
             (!event.transaction_id || event.transaction_id == matches.first.transaction_id) &&
             (!matches.first.order_id || matches.first.order_id == event.order_id)
        raise Invalid, "Conflicting Coinbase legacy transaction linkage"
      end
      merge_settlement(matches.first, event)
    end
    @events = modern + legacy.reject { |event| event.external_ids(primary).any? { |id| aliases.key?(id) } }
    keys = events.flat_map { |event| event.external_ids(primary) }
    raise Invalid, "Ambiguous Coinbase transaction identity" unless keys.uniq == keys
    pair_movements
    @events.sort_by! { |event| [ event.time, event.qty.negative? ? 1 : 0, event.wallet_id, event.id ] }
  end

  def complete? = @complete

  # Proof validation belongs to the exact settlement FX consumer.
  def settlement_fx_evidence = @settlement_fx_evidence.deep_dup

  # Only incomplete completed retail settlements merit an optional detail read.
  def settlement_detail_candidates
    events.select { |event| !event.legacy && %w[buy sell].include?(event.type) &&
      !event.verified_settlement && event.fee_status != "different_currency" }
  end

  # Bind all accepted rows (even zero-unit rows) and inferred pair identities;
  # API pagination and JSON object key order are not evidence changes.
  def anchor_evidence(cutoff)
    rows = events.select { |event| event.time <= cutoff }
      .sort_by { |event| [ event.wallet_id, event.id, event.legacy ? 1 : 0 ] }
      .map { |event| [ event.wallet_id, event.id, event.type, event.legacy, event.row, event.pair ] }
    { "count" => rows.size, "sha256" => self.class.digest(rows) }
  end

  def self.digest(value)
    Digest::SHA256.hexdigest(JSON.generate(canonical(value)))
  end

  # Location and decimal spelling are transport details. An absent fee and
  # an explicit zero are distinct; duplicate aliases attest one fee, not two.
  def self.network_fee(row)
    network = row["network"]
    raise Invalid, "Invalid Coinbase network fee evidence" unless network.nil? || network.is_a?(Hash)

    fees = [ row["transaction_fee"], network&.fetch("transaction_fee", nil) ].compact.map { |value| money(value) }
    raise Invalid, "Conflicting Coinbase network fee evidence" if fees.size == 2 && fees.first != fees.last

    fees.first
  end

  def self.money(value)
    return [ nil, nil ] if value.nil?
    unless value.is_a?(Hash) && value["currency"].is_a?(String) && value["currency"].match?(/\A[A-Z][A-Z0-9]{1,9}\z/)
      raise Invalid, "Invalid Coinbase money currency"
    end
    [ decimal(value["amount"]), value["currency"] ]
  end

  # The authority is the caller's reviewed membership, not the digest or API listing.
  def self.roster_pin(primary:, asset:, members:)
    unless primary.is_a?(String) && primary.match?(IDENTITY_PATTERN) && members.is_a?(Hash) && members[primary] == asset &&
        members.all? { |id, code| id.is_a?(String) && id.match?(IDENTITY_PATTERN) && (code == asset || (asset == "ETH" && code == "ETH2")) }
      raise Invalid, "Invalid admitted Coinbase source roster"
    end
    binding = { "primary" => primary, "asset" => asset, "members" => members.dup }
    binding.merge("sha256" => digest(binding))
  end

  class << self
    def decimal(value)
      unless value.is_a?(String) && value.match?(/\A[+-]?\d{1,15}(?:\.\d{1,24})?\z/)
        raise Invalid, "Invalid Coinbase decimal"
      end
      BigDecimal(value)
    end

    private

      def canonical(value)
        case value
        when Hash then value.keys.sort.to_h { |key| [ key, canonical(value.fetch(key)) ] }
        when Array then value.map { |item| canonical(item) }
        else value
        end
      end
  end

  private

    def array(payload, key)
      value = payload.fetch(key, [])
      raise Invalid, "Invalid Coinbase #{key} collection" unless value.is_a?(Array) && value.all?(Hash)
      value
    end

    def normalize(row, legacy_type: nil)
      return if %w[pending canceled cancelled failed expired].include?(row["status"])
      raise Invalid, "Unrecognized Coinbase event status" unless row["status"] == "completed"
      type = legacy_type || row["type"]
      raise Invalid, "Unsupported completed Coinbase activity type" unless LABELS.key?(type)

      id = identity(row["id"])
      wallet = row["source_wallet_id"] || @primary
      code = row.dig("amount", "currency")
      expected = wallets[wallet]&.first || (!complete? && wallet == @primary && @asset)
      unless code == expected && (!complete? || (legacy_type && !row.key?("source_currency")) || (row["source_wallet_id"] && row["source_currency"] == code))
        raise Invalid, "Coinbase event wallet or asset mismatch"
      end
      qty = self.class.decimal(row.dig("amount", "amount"))
      qty = -qty.abs if type == "sell" && legacy_type
      if qty.round(18) != qty || (type == "sell" && !qty.negative?) ||
          (%w[buy staking_reward interest receive].include?(type) && !qty.positive?)
        raise Invalid, "Invalid Coinbase event quantity"
      end

      event = Event.new(row: row, wallet_id: wallet, id: id, legacy: !!legacy_type, type: type,
        time: parse_time(row["created_at"]), qty: qty, currency: @currency, label: LABELS.fetch(type),
        price: 0.to_d, amount: 0.to_d, fee: 0.to_d, fee_status: "not_applicable")
      identity(event.transaction_id) if event.transaction_id
      identity(event.order_id) if event.order_id
      if %w[buy sell].include?(type)
        settlement(event, legacy_type ? row : (row[type] || {}))
      elsif type == "advanced_trade_fill"
        advanced_fill(event)
      else
        noncash(event)
      end
      event
    end

    def merge_settlement(event, supplemental)
      if event.row.key?("linked_legacy_order") && event.row["linked_legacy_order"] != supplemental.row
        raise Invalid, "Conflicting Coinbase supplemental order rows"
      end
      modern = event.row[event.type] || {}
      combined = %w[subtotal total fee unit_price].to_h do |key|
        left, right = modern[key], supplemental.row[key]
        if left && right && money(left) != money(right)
          raise Invalid, "Conflicting Coinbase settlement #{key} evidence"
        end
        [ key, left || right ]
      end
      event.row = event.row.merge("linked_legacy_order" => supplemental.row)
      settlement(event, combined)
    end

    def settlement(event, details)
      raise Invalid, "Invalid Coinbase settlement details" unless details.is_a?(Hash)
      event.acquisition_cost = event.basis_reason = nil
      subtotal, subtotal_ccy = money(details["subtotal"])
      total, total_ccy = money(details["total"])
      fee, fee_ccy = money(details["fee"])
      unit, unit_ccy = money(details["unit_price"])
      native, native_ccy = money(event.row["native_amount"])
      settlement_ccy = [ subtotal_ccy, total_ccy, unit_ccy ].compact.uniq
      raise Invalid, "Conflicting Coinbase settlement currencies" if settlement_ccy.many?
      currency = settlement_ccy.first || native_ccy || @currency
      sign = event.type == "buy" ? 1 : -1
      if [ subtotal, total, fee, unit ].compact.any?(&:negative?)
        raise Invalid, "Negative Coinbase settlement component"
      end
      if fee && fee_ccy != currency
        event.fee_status = "different_currency"
        fee = nil
      elsif fee
        event.fee_status = "explicit"
      elsif subtotal && total
        fee = sign * (total - subtotal)
        event.fee_status = "total_minus_subtotal"
      else
        event.fee_status = "unknown"
      end
      if fee && (fee.negative? || (subtotal && total && total != subtotal + sign * fee))
        raise Invalid, "Inconsistent Coinbase settlement fee"
      end
      subtotal ||= total - sign * fee if total && fee
      total ||= subtotal + sign * fee if subtotal && fee
      if subtotal&.negative? || total&.negative?
        raise Invalid, "Invalid Coinbase settlement total"
      end

      event.currency = currency
      native_value = native.abs if native && native_ccy == currency
      event.amount = sign * (total || native_value || subtotal || 0.to_d)
      event.price = subtotal ? subtotal / event.qty.abs : unit || (native_value / event.qty.abs if native_value) || 0.to_d
      event.fee = fee || 0.to_d # NOT NULL column; the status is authoritative when no fee is known.
      event.verified_settlement = !total.nil? && !fee.nil?
      if event.qty.positive? && total&.positive? && event.fee_status != "different_currency"
        event.acquisition_cost = total # Total already includes the settlement fee.
      elsif event.qty.positive?
        event.basis_reason = "unverified_purchase_cost"
      end
    end

    # App v2 documents a per-fill commission in the product's quote currency,
    # not the account's native_amount currency. Do not price a quote-side leg
    # by multiplying its units by a base-asset unit price.
    def advanced_fill(event)
      fill = event.row[event.type]
      match = /\A([A-Z][A-Z0-9]{1,9})-([A-Z][A-Z0-9]{1,9})\z/.match(fill["product_id"].to_s) if fill.is_a?(Hash)
      unless match && match[1] == event.row.dig("amount", "currency") && match[1] != match[2] &&
          ((fill["order_side"] == "BUY" && event.qty.positive?) || (fill["order_side"] == "SELL" && event.qty.negative?))
        raise Invalid, "Coinbase Advanced Trade fill requires a matching signed base-asset leg"
      end
      identity(fill["order_id"])
      price = self.class.decimal(fill["fill_price"])
      fee = self.class.decimal(fill["commission"])
      gross = price * event.qty.abs
      net = event.qty.positive? ? gross + fee : gross - fee
      raise Invalid, "Invalid Coinbase Advanced Trade fill settlement" unless price.positive? && !fee.negative? && !net.negative?

      event.label = event.qty.positive? ? "Buy" : "Sell"
      event.currency = match[2]
      event.price, event.fee, event.fee_status = price, fee, "explicit"
      event.amount = event.qty.positive? ? net : -net
      event.verified_settlement = true
      event.acquisition_cost = net if event.qty.positive?
    end

    def noncash(event)
      type = event.type
      return if INTERNAL_TYPES.include?(type)

      native, currency = money(event.row["native_amount"])
      event.currency = currency || @currency
      if event.reward? || type == "trade"
        event.price = native.abs / event.qty.abs if native && !event.qty.zero?
        if event.reward?
          event.fee_status = "net_quantity"
        else
          event.acquisition_cost = native.abs if event.qty.positive? && native && !native.zero?
          event.basis_reason = "missing_positive_native_value" if event.qty.positive? && !event.acquisition_cost
          event.fee_status = "unknown"
        end
      elsif event.qty.positive?
        event.basis_reason = type == "tx" ? "unclassified_incoming_activity" : "unknown_original_transfer_cost"
      end
      if NETWORK_FEE_TYPES.include?(type) && self.class.network_fee(event.row)
        event.fee_status = "network_fee_in_raw_evidence"
      end
    end

    def pair_movements
      trades = events.select { |e| e.type == "trade" && e.row.dig("trade", "id").present? }
      trades.group_by { |e| e.row.dig("trade", "id") }.each_value do |group|
        next unless group.size == 2 && group.map { |e| e.row.dig("amount", "currency") }.sort == %w[ETH ETH2]
        pair(*group) if group.sum(&:qty).zero? && !group.first.qty.zero?
      end

      events.select { |e| INTERNAL_TYPES.include?(e.type) }.group_by { |e| [ e.type, e.qty.abs ] }.each_value do |group|
        group.each do |event|
          next if event.pair || event.qty.zero?
          candidates = group.select { |other| opposite_leg?(event, other) }
          next unless candidates.one? && group.count { |other| opposite_leg?(candidates.first, other) } == 1
          pair(event, candidates.first)
        end
      end
      events.each do |event|
        next unless INTERNAL_TYPES.include?(event.type) && !event.pair && event.qty.positive?
        event.basis_reason = "unpaired_internal_movement"
      end
    end

    def opposite_leg?(event, other)
      event.qty == -other.qty && event.wallet_id != other.wallet_id && (event.time - other.time).abs <= 5
    end

    def pair(a, b)
      return if a.wallet_id == b.wallet_id

      [ [ a, b ], [ b, a ] ].each do |event, other|
        event.pair = { "wallet_id" => other.wallet_id, "transaction_id" => other.id }
        event.label = "Transfer"
        event.acquisition_cost = event.basis_reason = nil
        event.price = 0.to_d
        event.fee_status = "not_applicable"
      end
    end

    def money(value)
      self.class.money(value)
    end

    def identity(value)
      unless value.is_a?(String) && value.match?(IDENTITY_PATTERN)
        raise Invalid, "Invalid Coinbase event identity"
      end
      value
    end

    def parse_time(value)
      Time.iso8601(value.to_s)
    rescue ArgumentError
      raise Invalid, "Invalid Coinbase event time"
    end
end
