# Writes source-owned activities only; client/reporting edits remain untouched.
class CoinbaseAccount::ActivityWriter
  class Conflict < StandardError; end

  attr_reader :entry_ids, :protected_count

  def initialize(account:, wallet:, asset:)
    @account, @wallet, @asset = account, wallet, asset
    @entry_ids = []
    @protected_count = 0
  end

  # Run under the account lock, before materializing the holding or any entry.
  def reconcile(events, completed_transaction_identities:)
    aliases = @account.entries.where(external_id: events.flat_map { |event| event.external_ids(@wallet) })
    owned = @account.entries.where(source: "coinbase", entryable_type: "Trade")
    entries = aliases.or(owned).order(:id).lock.to_a
    by_external_id = entries.group_by(&:external_id)
    @trades = Trade.where(id: entries.select(&:trade?).map(&:entryable_id)).order(:id).lock.index_by(&:id)
    stable = Hash.new { |hash, key| hash[key] = [] }
    unbound_orders = []
    entries.each do |entry|
      next unless entry.source == "coinbase" && entry.trade?
      trade = @trades.fetch(entry.entryable_id)
      previous = trade.extra["coinbase"]
      order_type = entry.external_id.to_s[/\Acoinbase_(buy|sell)_/, 1]
      if (transaction_id = previous&.fetch("transaction_id", nil))
        identity = accepted_transaction_identity!(entry, previous, transaction_id)
        stable[identity] << entry
      elsif order_type
        unbound_orders << [ entry, order_type, previous&.fetch("wallet_id", nil) ]
      end
    end

    if completed_transaction_identities && !stable.keys.all? { |identity| completed_transaction_identities.include?(identity) }
      raise Conflict, "Coinbase complete refresh must retain every accepted wallet transaction as completed"
    end

    claimed = Set.new
    @matches = events.map do |event|
      matches = event.external_ids(@wallet).flat_map { |id| by_external_id.fetch(id, []) }
      matches.concat(stable.fetch(event.transaction_identity, []))
      matches.uniq!
      entry = matches.first
      if matches.size > 1 || (entry && !claimed.add?(entry.id))
        raise Conflict, "Multiple Coinbase identities claim one native trade or source event"
      end
      if entry && !(entry.source == "coinbase" && entry.trade?)
        raise Conflict, "Coinbase identity collides with a non-Coinbase or non-trade entry"
      end
      incoming = provenance(event)
      previous = @trades.fetch(entry.entryable_id).extra["coinbase"] if entry
      verify_accepted_evidence!(previous, incoming) if previous
      [ event, entry, incoming ]
    end

    @matches.each do |event, entry|
      next if entry || !event.transaction_identity || event.order_id
      if unbound_orders.any? { |old, type, wallet| !claimed.include?(old.id) && type == event.type && (!wallet || wallet == event.wallet_id) }
        raise Conflict, "Unmatched legacy order may duplicate a Coinbase transaction; explicit source linkage is required"
      end
    end
  end

  def process(security:, provider_security:)
    @security, @provider_security = security, provider_security
    @matches.each { |event, entry, incoming| write(event, entry, incoming) }
  end

  private
    def accepted_transaction_identity!(entry, provenance, transaction_id)
      wallet_id = provenance["wallet_id"]
      raw = provenance["raw"]
      legacy = provenance.dig("accepted_facts_v1", "legacy")
      raw_id = legacy == true ? raw&.dig("transaction", "id") : raw&.dig("id")
      if legacy.nil? && raw_id != transaction_id
        raw_id = raw&.dig("transaction", "id") # pre-witness legacy rows
      end
      external_ids = CoinbaseAccount::ActivityHistory::Event.external_ids_for(@wallet, wallet_id, transaction_id,
        provenance["source_type"], provenance["order_id"])
      unless wallet_id.present? && (raw&.fetch("source_wallet_id", @wallet) == wallet_id) &&
          raw_id == transaction_id && external_ids.include?(entry.external_id)
        raise Conflict, "Coinbase accepted transaction identity is not bound to the native entry"
      end
      [ wallet_id, transaction_id ]
    end

    def write(event, entry, incoming)
      external_ids = event.external_ids(@wallet)
      kind = event.label == "Transfer" ? "Transfer" : event.label
      notes = [ event.row["description"], event.row.dig("details", "title"), event.row.dig("details", "subtitle") ].compact_blank
      notes << "Coinbase #{event.type.tr('_', ' ')} (paired wallet movement)" if event.pair
      notes << "Coinbase #{event.type.tr('_', ' ')} (original acquisition cost unknown)" if event.basis_reason == "unknown_original_transfer_cost"
      notes << "Coinbase fee not verified" if %w[unknown different_currency].include?(event.fee_status)
      trade_attrs = { qty: event.qty, price: event.price.round(10), currency: event.currency,
                      fee: event.fee.round(4), investment_activity_label: event.label, security_id: @security.id }
      entry_attrs = { date: event.date, amount: event.amount.round(4), currency: event.currency }
      if entry
        trade = @trades.fetch(entry.entryable_id)
        # Check the actual Trade under its row lock as well as Entry's
        # combined lock view; a child-only edit must never be overwritten.
        if entry.protected_from_sync? || entry.reconciled? || entry.locked_field_names.any? || trade.locked_attributes.present?
          @protected_count += 1
        else
          persist(entry, trade, event, entry_attrs, trade_attrs, incoming)
        end
      else
        entry = @account.entries.create!(**entry_attrs, source: "coinbase", external_id: external_ids.first,
          name: "#{kind} #{event.qty.abs.to_s('F')} #{@security.ticker}", notes: notes.join(" - ").presence,
          entryable: Trade.new(**trade_attrs, extra: { "coinbase" => incoming }))
      end
      @entry_ids << entry.id
    end

    def provenance(event)
      { "wallet_id" => event.wallet_id, "transaction_id" => event.transaction_id,
        "order_id" => event.order_id, "source_type" => event.type,
        "cashless_wallet" => true, "raw" => event.row, "pair" => event.pair,
        "fee_status" => event.fee_status, "verified_fee" => (event.fee.to_s("F") if %w[explicit total_minus_subtotal].include?(event.fee_status)),
        "basis_reason" => event.basis_reason, "native_acquisition_cost" => event.acquisition_cost&.to_s("F"),
        "accepted_facts_v1" => accepted_facts(event) }.compact
    end

    # Use exact normalized values rather than the rounded ledger columns or
    # Entry.date: the projector's intraday ordering and settlement rely on them.
    def accepted_facts(event)
      { "id" => event.id, "legacy" => event.legacy, "time" => event.time.to_r.to_s,
        "asset" => event.row.dig("amount", "currency"), "label" => event.label,
        "quantity" => event.qty.to_s("F"), "currency" => event.currency,
        "price" => event.price.to_s("F"), "amount" => event.amount.to_s("F"), "fee" => event.fee.to_s("F"),
        "verified_settlement" => event.verified_settlement == true }
    end

    def persist(entry, trade, event, entry_attrs, trade_attrs, provenance)
      if trade.extra["coinbase"]
        unless matching_projection?(entry, trade, entry_attrs, trade_attrs)
          raise Conflict, "Native Coinbase trade no longer matches previously accepted activity facts"
        end
        return
      end

      verify_old_trade!(entry, trade, event, entry_attrs, trade_attrs)
      unless matching_projection?(entry, trade, entry_attrs, trade_attrs)
        provenance["repair_before"] = { "entry_amount" => entry.amount.to_s("F"), "entry_currency" => entry.currency,
          "trade_price" => trade.price.to_s("F"), "trade_currency" => trade.currency, "trade_fee" => trade.fee.to_s("F"),
          "trade_label" => trade.investment_activity_label, "security_id" => trade.security_id }
      end
      trade.assign_attributes(**trade_attrs, extra: trade.extra.merge("coinbase" => provenance))
      trade.save! if trade.changed?
      entry.assign_attributes(entry_attrs)
      entry.save! if entry.changed?
    end

    def verify_accepted_evidence!(previous, incoming)
      # First admission may combine authenticated modern and legacy details.
      # Later alias/fee/settlement upgrades must not replace already accepted
      # evidence in routine sync; they need an explicit, audited repair path.
      # Pre-witness rows do not have exact normalized facts for comparison,
      # so accept only their original raw evidence (and matching projection).
      history = CoinbaseAccount::ActivityHistory
      type = incoming.fetch("source_type")
      previous_row = previous.fetch("raw")
      incoming_row = incoming.fetch("raw")
      if history::NETWORK_FEE_TYPES.include?(type) && history.network_fee(previous_row) != history.network_fee(incoming_row)
        raise Conflict, "Coinbase replay changed previously accepted network fee evidence"
      end
      ignored = [ "repair_before", previous.key?("accepted_facts_v1") ? "raw" : "accepted_facts_v1" ]
      if history::REWARD_TYPES.include?(type)
        old_mark = history.money(previous_row["native_amount"])
        unless old_mark == history.money(incoming_row["native_amount"])
          raise Conflict, "Coinbase replay changed previously accepted reward mark evidence"
        end
        # Older revisions mislabeled the original mark as acquisition cost (or
        # required a positive mark). Accept only that exact legacy encoding;
        # never consume it as principal or rewrite the native evidence.
        legacy_reward = if old_mark.first && !old_mark.first.zero?
          { "native_acquisition_cost" => old_mark.first.abs.to_s("F") }
        else
          { "basis_reason" => "missing_positive_native_value" }
        end
        if previous.slice("native_acquisition_cost", "basis_reason") == legacy_reward
          ignored.concat(legacy_reward.keys)
        end
      end
      if previous.key?("accepted_facts_v1") && incoming["order_id"].nil? && previous["transaction_id"].present? &&
          previous.values_at("wallet_id", "transaction_id") == incoming.values_at("wallet_id", "transaction_id")
        ignored << "order_id" # Only disappearance; retain the original alias and all accepted facts.
      end
      unless previous.except(*ignored) == incoming.except(*ignored)
        raise Conflict, "Coinbase replay changed previously accepted activity facts; evidence upgrades require explicit review"
      end
      if previous.key?("accepted_facts_v1") && previous["fee_status"] == "different_currency" &&
          foreign_fee_settlement(previous) != foreign_fee_settlement(incoming)
        raise Conflict, "Coinbase replay changed previously accepted foreign-fee settlement evidence"
      end
    end

    def foreign_fee_settlement(provenance)
      raw = provenance.fetch("raw")
      details, supplemental = if provenance.dig("accepted_facts_v1", "legacy")
        [ raw, {} ]
      else
        [ raw[provenance.fetch("source_type")] || {}, raw["linked_legacy_order"] || {} ]
      end
      # Use the same effective fields as settlement normalization, without
      # binding optional order aliases, formatting, or unused price marks.
      components = %w[subtotal total fee]
      components << "unit_price" unless details["subtotal"] || supplemental["subtotal"]
      components.map do |component|
        value = details[component] || supplemental[component]
        [ BigDecimal(value.fetch("amount")), value.fetch("currency") ] if value
      end
    end

    def matching_projection?(entry, trade, entry_attrs, trade_attrs)
      entry_attrs.all? { |field, value| entry.public_send(field) == value } &&
        trade_attrs.all? { |field, value| trade.public_send(field) == value }
    end

    def verify_old_trade!(entry, trade, event, entry_attrs, trade_attrs)
      unless entry.date == event.date && trade.qty == event.qty && matching_old_security?(trade) &&
          (trade.investment_activity_label.blank? || trade.investment_activity_label == event.label)
        raise Conflict, "Existing Coinbase trade does not match verified source date, quantity, security or type"
      end
      canonical = entry.amount == entry_attrs[:amount] && entry.currency == trade.currency && trade.currency == event.currency &&
        trade.price == trade_attrs[:price] && trade.fee == trade_attrs[:fee]
      return if canonical

      if %w[buy sell].include?(event.type) && entry.currency == trade.currency && trade.fee.zero?
        legacy = entry.external_id.start_with?("coinbase_buy_", "coinbase_sell_")
        details = legacy ? (event.row["linked_legacy_order"] || (event.row if event.legacy)) : event.row[event.type]
        native = event.row["native_amount"] || {}
        old_currency = legacy ? details&.dig("total", "currency") : native["currency"]
        if legacy
          old_amount = details&.dig("total", "amount")&.to_d
          old_price = details&.dig("unit_price", "amount")&.to_d
          # If the new payload contains only the explicitly linked order ID,
          # verify previous economics against the independently known total
          # and subtotal-derived unit price, not just the alias.
          old_amount ||= event.amount.abs if event.fee_status.in?(%w[explicit total_minus_subtotal])
          old_price ||= event.price.round(10) if old_amount
          old_currency ||= event.currency
        else
          subtotal = details&.dig("subtotal", "amount").to_d
          old_amount = subtotal.positive? ? subtotal : native["amount"].to_d.abs
          old_price = (old_amount / event.qty.abs).round(8)
          # The original BTC import stored the verified EUR subtotal and its
          # unit price under a USD label. Only admit that exact old shape.
          if @asset == "BTC" && event.type == "buy" && subtotal.positive? && event.currency == "EUR" &&
              old_currency == "EUR" && trade.currency == "USD" && event.acquisition_cost
            old_currency = "USD"
          end
        end
        old_signed = event.qty.positive? ? -old_amount : old_amount if old_amount
        return if old_currency == trade.currency && old_signed&.round(4) == entry.amount && old_price&.round(10) == trade.price
      end
      raise Conflict, "Existing Coinbase trade does not match the verified pre-repair economics"
    end

    def matching_old_security?(trade)
      [ @security.id, @provider_security.id ].include?(trade.security_id) ||
        (trade.security.ticker == "CRYPTO:#{@asset}" && trade.security.exchange_operating_mic.in?([ nil, "", "XCBS" ]))
    end
end
