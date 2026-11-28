class TradeRepublicAccount::HoldingsProcessor
  include TradeRepublicAccount::DataHelpers

  module CryptoPositionSecurity
    private

      def crypto_position_security(isin, name)
        symbol = crypto_symbol_for_isin(isin)
        return unless symbol

        Security.find_by(ticker: "#{symbol}#{currency}", exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC, offline: false) ||
          Security.find_by(ticker: "CRYPTO:#{symbol}") || resolve_crypto_security(isin, name)
      end
  end
  include CryptoPositionSecurity

  def initialize(trade_republic_account, exchange_securities: nil)
    @trade_republic_account = trade_republic_account
    @exchange_securities = exchange_securities
    @prefetched_listings = !exchange_securities.nil?
  end

  def process(strict: false)
    return unless account.present?
    return capture_positions! if @trade_republic_account.positions_valued?

    positions = @trade_republic_account.positions
    # Zero is valid membership evidence, not a holding to import. Omit it
    # from the strict path's current IDs so unlocked stale copies can close.
    positions = positions.reject { |row| parse_decimal(row["quantity"])&.zero? } if strict
    processed_count = positions.count do |position|
      processed = process_position(position.with_indifferent_access, strict: strict)
      if strict && !processed
        raise Provider::TradeRepublicClient::ProviderUnavailable, "Cannot publish Trade Republic position #{position["isin"]}"
      end
      processed
    end

    # A validated, complete snapshot is authoritative. Reconcile only after
    # every position was imported successfully; partial provider data must
    # preserve existing holdings.
    if @trade_republic_account.positions_snapshot_complete? && processed_count == positions.size
      reconcile_stale_holdings!(positions)
    end
  end

  # The broker observes one portfolio. Capture it before wallet routing so a
  # partial refresh cannot lose a previously observed position when Crypto links.
  def capture_positions!(only_if_missing: false)
    source = @trade_republic_account.crypto? ? @trade_republic_account.sibling("portfolio") : @trade_republic_account
    return unless source

    source.with_lock do
      next if only_if_missing && (source.position_snapshot.to_h["version"] || !source.holdings_snapshot_complete?)

      capture_source(source)
    end
  end

  private

    def capture_source(source)
      observed_at = source.last_positions_sync
      return unless observed_at

      now = Time.current
      raw = source.raw_positions_payload
      malformed_membership! unless raw.is_a?(Array) && observed_at <= now
      complete = source.holdings_snapshot_complete?
      state = TradeRepublicAccount::PositionState.new(source)
      digest = Digest::SHA256.hexdigest([ "all_positions", raw, observed_at.utc.iso8601(9), complete ].to_json)
      snapshot = state.data
      return if snapshot["payload_digest"] == digest

      prior = snapshot.fetch("positions", {}).to_h { |id, row| [ row["isin"], id ] }
      isins = Set.new
      security_ids = Set.new
      positions = raw.map do |position|
        malformed_membership! unless position.is_a?(Hash)
        position = position.with_indifferent_access
        malformed_membership! unless position[:isin].is_a?(String)
        isin = position[:isin].strip.upcase
        qty = parse_decimal(position[:quantity])
        malformed_membership! unless isin.present? && isins.add?(isin) && qty&.finite? && !qty.negative?

        security = capture_security(isin, position, prior[isin])
        malformed_membership! unless security && security_ids.add?(security.id)

        price = parse_decimal(position[:price])
        price_source = position[:price_source].to_s
        price_at = quote_time(position[:price_observed_at])
        quote_currency = position[:price_currency]
        priced = price&.finite? && price.positive? && quote_currency.is_a?(String) && quote_currency.match?(/\A[A-Z]{3}\z/) &&
          price_at && price_at <= now && %w[ticker market_value].include?(price_source)
        basis = parse_decimal(position[:average_cost])
        {
          security_id: security.id, isin: isin, crypto: TradeRepublicAccount.crypto_position?(position), qty: qty,
          currency: priced ? quote_currency : nil, price: priced ? price : nil,
          price_observed_at: priced ? price_at : nil, price_source: priced ? price_source : nil,
          price_carried_forward: position[:price_carried_forward] == true,
          cost_basis: basis&.finite? && basis.positive? ? basis : nil
        }
      end
      state.apply!(positions: positions, observed_at: observed_at, complete: complete, payload_digest: digest, all_positions: true)
    end

    def capture_security(isin, position, prior_id)
      # Resolve the incoming identity without rematching old holdings/trades.
      mic = mic_for_exchange_slug(position[:exchange_slug])
      if mic && !Provider::TradeRepublicClient.bond_placeholder_listing?(position[:symbol], position[:exchange_slug]) &&
          (symbol = usable_exchange_symbol(position[:symbol], isin))
        listed = exchange_securities[[ symbol, mic ]] || Security.find_by_ticker_and_exchange(ticker: symbol, exchange_operating_mic: mic)
        return listed if listed
      end
      (Security.find_by(id: prior_id) if prior_id) ||
        crypto_position_security(isin, position[:name]) || resolve_offline_isin_security(isin, position[:name])
    end

    def cached_exchange_security(symbol, mic, name)
      return super unless @prefetched_listings

      exchange_securities[[ symbol, mic ]] || Security.find_by_ticker_and_exchange(ticker: symbol, exchange_operating_mic: mic)
    end

    def malformed_membership!
      raise Provider::TradeRepublicClient::MalformedResponse, "Invalid cached Trade Republic position membership"
    end

    def quote_time(raw)
      Time.iso8601(raw) if raw.is_a?(String) && raw.match?(/(?:Z|[+-]\d{2}:?\d{2})\z/)
    rescue ArgumentError
      nil
    end

    def account
      @trade_republic_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    def currency
      @trade_republic_account.currency
    end

    def process_position(position, strict:)
      isin = position[:isin].to_s
      return if isin.blank?

      quantity = parse_decimal(position[:quantity])
      return unless quantity&.finite? && quantity.positive?

      price = native_position_price(position)
      unless price&.finite? && price.positive?
        DebugLogEntry.capture(category: "sync", level: "warn", source: "trade_republic", provider_key: "trade_republic",
          family: @trade_republic_account.trade_republic_item.family, account: account,
          message: "TradeRepublicAccount::HoldingsProcessor - Quote unavailable",
          metadata: { isin: isin, trade_republic_account_id: @trade_republic_account.id })
        return false
      end

      security = if crypto_symbol_for_isin(isin)
        crypto_position_security(isin, position[:name]) || resolve_offline_isin_security(isin, position[:name])
      else
        resolve_security(isin, position[:name], symbol: position[:symbol], exchange_slug: position[:exchange_slug])
      end
      return unless security

      amount = quantity * price
      date   = Date.current

      external_id = "#{position_external_id_prefix}#{isin}_#{date}"
      provider_id = @trade_republic_account.account_provider&.id
      retained = account.holdings.find_by(external_id: external_id)
      return false if retained && (retained.date != date || retained.account_provider_id != provider_id)

      holding = import_adapter.import_holding(
        security:           security,
        quantity:           quantity,
        amount:             amount,
        currency:           currency,
        date:               date,
        price:              price,
        cost_basis:         parse_decimal(position[:average_cost]),
        external_id:        external_id,
        source:             "trade_republic",
        account_provider_id: @trade_republic_account.account_provider&.id,
        delete_future_holdings: false
      )

      # Correct the placeholder only on the current, proven provider row;
      # never move or merge older snapshots under the guise of a quote refresh.
      if holding&.persisted? && holding.date == date && holding.external_id == external_id &&
          holding.account_provider_id == @trade_republic_account.account_provider&.id &&
          !holding.security_locked? && holding.security_id == security.id &&
          Provider::TradeRepublicClient.bond_placeholder_listing?(position[:symbol], position[:exchange_slug]) &&
          holding.provider_security&.ticker == Provider::TradeRepublicClient::BOND_PLACEHOLDER_SYMBOL
        holding.update!(provider_security_id: security.id)
      end
      return true unless strict

      holding&.persisted? && holding.reload.qty.positive?
    rescue => e
      raise if strict

      DebugLogEntry.capture(
        category: "sync",
        level: "error",
        message: "TradeRepublicAccount::HoldingsProcessor - Failed to process position #{isin}: #{e.message}",
        source: "trade_republic",
        family: @trade_republic_account.trade_republic_item.family,
        provider_key: "trade_republic",
        metadata: { isin: isin, trade_republic_account_id: @trade_republic_account.id }
      )
      false
    end

    def native_position_price(position)
      price = parse_decimal(position[:price])
      from = position[:price_currency]
      return unless from.is_a?(String) && from.match?(/\A[A-Z]{3}\z/) && price&.finite? && price.positive?

      at = quote_time(position[:price_observed_at])
      return unless at && at <= Time.current && %w[ticker market_value].include?(position[:price_source])
      return price if from == currency

      date = at.in_time_zone.to_date
      rate = ExchangeRate.where(from_currency: from, to_currency: currency, date: (date - 5)..date)
        .order(date: :desc).pick(:rate)
      return unless rate&.finite? && rate.positive?

      price * rate
    end

    def position_external_id_prefix
      "trade_republic_position_#{@trade_republic_account.trade_republic_account_id}_"
    end

    def reconcile_stale_holdings!(positions)
      provider_id = @trade_republic_account.account_provider&.id
      return if provider_id.blank?

      prefix = position_external_id_prefix
      current_ids = positions.filter_map do |position|
        isin = position.with_indifferent_access[:isin].to_s
        isin.present? ? "#{prefix}#{isin}_#{Date.current}" : nil
      end
      holdings = account.holdings.where(account_provider_id: provider_id, date: Date.current, security_locked: false, cost_basis_locked: false)
        .where("external_id LIKE ?", "#{ActiveRecord::Base.sanitize_sql_like(prefix)}%#{ActiveRecord::Base.sanitize_sql_like("_#{Date.current}")}")
      holdings = holdings.where.not(external_id: current_ids) if current_ids.any?
      holdings.destroy_all
    end
end
