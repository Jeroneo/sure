# Closed days belong to accepted source activity, not the latest quantity poll.
class CoinbaseAccount::PortfolioHistoryMaterializer
  class Unavailable < StandardError; end
  MAX_CLOSE_WINDOWS = 8

  def self.for_account(account, sync:)
    sources = CoinbaseAccount.where(id: AccountProvider.where(account_id: account.id, provider_type: "CoinbaseAccount").select(:provider_id)).to_a
    governed = sources.select { |wallet| CoinbaseItem::Importer::HISTORY_CURRENCIES.include?(wallet.currency) }
    if governed.empty?
      if sources.empty? && sync.respond_to?(:parent) && sync.parent&.syncable_type == "CoinbaseItem"
        raise Unavailable, "Coinbase child no longer has its source link"
      end
      return
    end

    source = governed.first
    unless governed.one? && account.exclusive_coinbase_crypto_wallet? &&
        (!sync.respond_to?(:parent) || sync.parent&.syncable_type != "CoinbaseItem" || sync.parent.syncable_id == source.coinbase_item_id)
      raise Unavailable, "Coinbase closed history requires a dedicated, unchanged account route"
    end
    new(account, source)
  end

  def initialize(account, source)
    @account, @source = account, source
    @today = Time.current.utc.to_date
  end

  def materialize
    item = @source.coinbase_item
    routes = CoinbaseAccount.publication_routes(item)
    route = routes.find { |candidate| candidate.wallet_id == @source.id }
    unless route&.eligible?(item.family_id) && route.account_id == @account.id
      raise Unavailable, "Coinbase closed history route changed"
    end

    CoinbaseItem::Importer.require_admitted_history!(item.coinbase_accounts.to_a, routes, family_id: item.family_id)
    baseline = source_identity(@source)
    history = source_history(@source, route.currency)
    security_id = position_security(@account, route)
    quantities = closed_quantities(history)
    dates = quantities.filter_map { |date, qty| date if qty.positive? }
    quotes, cached_quotes, mapping = prepare_quotes(security_id, route, dates)
    fx = prepare_fx(history, route.currency)

    item.with_lock(requires_new: true) do
      wallets, accounts = CoinbaseAccount.lock_publication_routes!(item, routes)
      ActiveRecord::Base.uncached do
        wallet = wallets.fetch(route.wallet_id)
        account = accounts.fetch(route.account_id)
        CoinbaseItem::Importer.require_admitted_history!(wallets.values, routes, family_id: item.family_id)
        inputs = CoinbaseAccount::ClosedHistoryLineage.capture_inputs(wallet, route)
        unless Time.current.utc.to_date == @today && source_identity(wallet) == baseline && position_security(account, route) == security_id
          raise Unavailable, "Coinbase closed history inputs changed during price preflight"
        end

        validate_accepted_activity!(account, route, history, security_id)
        valuations = lock_valuations(account)
        holdings = account.holdings.reorder(:id).lock.to_a
        validate_valuations!(valuations, route, holdings, security_id, quantities, quotes)
        bases = daily_basis(history, wallet, route, holdings, fx)
        unless CoinbaseAccount::ClosedHistoryLineage.capture_inputs(wallet, route) == inputs
          raise Unavailable, "Coinbase closed history native inputs changed before publication"
        end
        publish_quotes!(security_id, route.currency, quotes, cached_quotes, mapping)
        published_holdings = publish(account, route, holdings, security_id, quantities, quotes, bases)
        CoinbaseAccount::ClosedHistoryLineage.record!(wallet, inputs: inputs, holdings: published_holdings, first_date: quantities.keys.min)
      end
    end
  end

  private
    def source_identity(wallet)
      wallet.attributes.slice("account_id", "coinbase_item_id", "currency", "raw_payload", "raw_transactions_payload", "current_balance")
    end

    def source_history(wallet, currency)
      CoinbaseAccount::ActivityHistory.new(wallet.raw_transactions_payload || {}, primary: wallet.account_id, asset: wallet.currency, currency: currency)
    end

    def position_security(account, route)
      trade_ids = account.trades.distinct.pluck(:security_id)
      quote_security = account.holdings.where(account_provider_id: route.link_id, currency: route.currency).order(date: :desc, id: :asc).pick(:security_id)
      ids = (trade_ids + [ quote_security ]).compact.uniq
      if ids.many? || account.entries.where(entryable_type: "Transaction").exists? || account.entries.trades.where.not(source: "coinbase").exists? ||
          account.entries.trades.where(source: nil).exists?
        raise Unavailable, "Coinbase closed history does not support mixed/manual financial activity"
      end
      ids.first
    end

    def validate_accepted_activity!(account, route, history, security_id)
      # Use the existing accepted-row reconciliation rules without invoking its
      # writer. Exact source legs survive ledger rounding and alias changes.
      CoinbaseAccount::ActivityWriter.new(account: account, wallet: route.source_id, asset: route.asset)
        .reconcile(history.events, completed_transaction_identities: history.completed_transaction_identities)
      entries = account.entries.trades.includes(:entryable).to_a
      by_fact = entries.group_by do |entry|
        evidence = entry.entryable.extra["coinbase"] || {}
        [ evidence["wallet_id"], evidence.dig("accepted_facts_v1", "id"), evidence.dig("accepted_facts_v1", "legacy") ]
      end
      accepted = history.events.all? do |event|
        matches = by_fact[[ event.wallet_id, event.id, event.legacy ]]
        next false unless matches&.one?

        entry = matches.first
        trade = entry.entryable
        next false unless event.external_ids(route.source_id).include?(entry.external_id) ||
          (event.transaction_id && trade.extra.dig("coinbase", "transaction_id") == event.transaction_id)
        unless entry.date == event.date
          raise Unavailable, "Coinbase native trade date differs from the accepted UTC event date"
        end

        entry.source == "coinbase" && trade.coinbase_wallet_activity? && trade.security_id == security_id &&
          entry.amount == event.amount.round(4) && entry.currency == event.currency &&
          trade.qty == event.qty.round(18) && trade.currency == event.currency && trade.price == event.price.round(10) &&
          trade.fee == event.fee.round(4) && trade.investment_activity_label == event.label &&
          trade.extra.dig("coinbase", "accepted_facts_v1", "quantity") == event.qty.to_s("F") &&
          trade.extra.dig("coinbase", "accepted_facts_v1", "time") == event.time.to_r.to_s
      end
      unless entries.size == history.events.size && accepted
        raise Unavailable, "Coinbase closed history requires exactly the accepted source trades; mixed/manual or unpublished activity found"
      end
    end

    def closed_quantities(history)
      if history.events.any? { |event| event.time > Time.current }
        raise Unavailable, "Coinbase closed history contains future activity"
      end
      legs = history.events.reject { |event| event.qty.zero? }.group_by(&:date)
      first = legs.keys.min
      return {} unless first && first < @today

      quantity = 0.to_d
      (first...@today).to_h do |date|
        quantity += legs.fetch(date, []).sum(&:qty)
        raise Unavailable, "Coinbase closed quantity is negative on #{date}" if quantity.negative?
        [ date, quantity ]
      end
    end

    def lock_valuations(account)
      entries = account.entries.where(entryable_type: "Valuation").where(date: ..@today).order(:id).lock.to_a
      kinds = Valuation.where(id: entries.map(&:entryable_id)).order(:id).lock.pluck(:id, :kind).to_h
      entries.map { |entry| [ entry, kinds.fetch(entry.entryable_id) ] }
    end

    def validate_valuations!(valuations, route, holdings, security_id, quantities, quotes)
      current = holdings.find do |holding|
        holding.date == @today && holding.security_id == security_id && holding.currency == route.currency && holding.account_provider_id == route.link_id
      end
      valuations.each do |entry, kind|
        next if kind == "current_anchor"

        qty = quantities.fetch(entry.date, 0.to_d)
        expected = if entry.date == @today
          current&.amount || 0.to_d
        elsif qty.positive?
          (qty * quotes.fetch(entry.date)).round(4)
        else
          0.to_d
        end
        # An interior opening observation is not an acquisition or balance
        # override. Without accepted ownership, do not erase an earlier value.
        next if kind == "opening_anchor" && expected.positive?
        next if entry.currency == route.currency && entry.amount == expected

        raise Unavailable, "Coinbase manual valuation conflicts with accepted source value on #{entry.date}"
      end
    end

    def valid_quote?(price)
      price&.finite? && price.positive?
    end

    def quote_rows(security_id, currency, dates, lock: false)
      scope = Security::Price.where(security_id: security_id, currency: currency, date: dates).order(:date, :id)
      scope = scope.lock("FOR NO KEY UPDATE") if lock
      scope.to_h { |row| [ row.date, row.attributes ] }
    end

    def quote_mapping(security)
      security&.attributes&.slice("ticker", "exchange_operating_mic", "price_provider", "offline")
    end

    def prepare_quotes(security_id, route, dates)
      return [ {}, {}, nil ] if dates.empty?

      currency = route.currency
      security = Security.find_by(id: security_id)
      provider = security.price_data_provider if security && !security.offline?
      pair = Provider::BinancePublic.parse_ticker(security.ticker) if provider.is_a?(Provider::BinancePublic)
      unless pair && pair[:binance_pair] && pair.values_at(:base, :display_currency) == [ route.asset, currency ]
        unavailable_quote!(currency, dates.first)
      end

      # No durable UTC-close provenance on Security::Price. Ask the configured
      # UTC candle provider for every required day, not just cache misses.
      window_size = Provider::BinancePublic::KLINE_MAX_LIMIT
      windows = dates.group_by { |date| (date - dates.first).to_i / window_size }.values
      if windows.size > MAX_CLOSE_WINDOWS
        raise Unavailable, "Coinbase closed quote range exceeds the request budget"
      end
      cached = quote_rows(security_id, currency, dates)
      quotes = windows.each_with_object({}) do |days, result|
        response = provider.fetch_security_prices(symbol: security.ticker, exchange_operating_mic: security.exchange_operating_mic,
          start_date: days.first, end_date: days.last)
        unavailable_quote!(currency, days.first) unless response.success?

        by_date = response.data.group_by(&:date)
        days.each do |date|
          matches = by_date.fetch(date, [])
          quote = matches.first
          price = BigDecimal(quote.price.to_s, exception: false)&.round(4) if matches.one?
          unless matches.one? && quote.currency == currency && quote.symbol == security.ticker &&
              quote.exchange_operating_mic == security.exchange_operating_mic && valid_quote?(price)
            unavailable_quote!(currency, date)
          end
          result[date] = price
        end
      end
      [ quotes, cached, quote_mapping(security) ]
    end

    def publish_quotes!(security_id, currency, quotes, cached, mapping)
      return if quotes.empty?

      security = Security.lock("FOR SHARE").find_by(id: security_id)
      unless quote_mapping(security) == mapping && quote_rows(security_id, currency, quotes.keys, lock: true) == cached
        raise Unavailable, "Coinbase closed quotes changed during publication; retry sync"
      end

      updates, inserts = [], []
      quotes.each do |date, price|
        row = { security_id: security_id, date: date, currency: currency, price: price, provisional: false }
        previous = cached[date]
        if previous.nil?
          inserts << row
        elsif previous.values_at("price", "provisional") != [ price, false ]
          updates << row
        end
      end
      key = %i[security_id date currency]
      updates.each_slice(200) { |batch| Security::Price.upsert_all(batch, unique_by: key, update_only: %i[price provisional]) }
      inserts.each_slice(200) do |batch|
        inserted = Security::Price.insert_all(batch, unique_by: key, returning: %w[id])
        unless inserted.rows.size == batch.size
          raise Unavailable, "Coinbase closed quotes changed during publication; retry sync"
        end
      end
    end

    def unavailable_quote!(currency, date)
      raise Unavailable, "Coinbase closed quote unavailable for #{currency} on #{date}"
    end

    def prepare_fx(history, currency)
      importer = CoinbaseItem::FxImporter.new
      dependencies = CoinbaseItem::FxImporter.historical_dependencies(history, currency: currency, through: @today.prev_day)
      proofs = importer.evidence_for(importer.prepare(dependencies))
      importer.validate_retained!(history.settlement_fx_evidence, proofs)
      proofs.to_h do |proof|
        [ proof.values_at("from_currency", "to_currency", "date"), BigDecimal(proof.fetch("rate")) ]
      end
    end

    def daily_basis(history, wallet, route, holdings, fx)
      anchor = wallet.raw_transactions_payload[CoinbaseAccount::BasisProjector::ANCHOR_KEY]
      opening = anchor&.fetch("opening")
      cutoff, opening_cost = validate_opening!(history, route, holdings, anchor, opening) if anchor
      tracker = Holding::CostBasisTracker.new
      quantity = 0.to_d
      unknown = false
      seeded = false

      events = history.events.reject { |event| event.pair || event.qty.zero? }.group_by(&:date)
      first_date = [ history.events.first&.date, cutoff&.getutc&.to_date ].compact.min
      return {} unless first_date

      (first_date...@today).to_h do |date|
        (events[date] || []).group_by(&:time).each_value do |group|
          if cutoff && !seeded && group.first.time > cutoff
            seeded = true
            unknown = false
            tracker = Holding::CostBasisTracker.new
            quantity = BigDecimal(opening.fetch("quantity"))
            tracker.buy(opening_cost, quantity)
          end
          unknown ||= group.any? { |event| event.qty.positive? } && group.any? { |event| event.qty.negative? }
          group.each do |event|
            quantity += event.qty
            unknown ||= quantity.negative? || event.type == "unstaking_transfer" || (seeded && !forward_basis_event?(event))
            cost = event.qty.positive? ? acquisition_cost(event, route.currency, fx) : nil
            tracker.apply(cost && cost / event.qty, event.qty)
          end
          unknown = false if quantity.zero?
        end
        if cutoff && !seeded && cutoff.getutc.to_date <= date
          seeded = true
          unknown = false
          tracker = Holding::CostBasisTracker.new
          quantity = BigDecimal(opening.fetch("quantity"))
          tracker.buy(opening_cost, quantity)
        end
        basis = CoinbaseAccount::BasisProjector.economic_basis(tracker.average_cost) unless unknown
        [ date, basis ]
      end
    end

    def validate_opening!(history, route, holdings, anchor, opening)
      cutoff = Time.iso8601(opening.fetch("cutoff"))
      expected = opening.fetch("holding").except("cost_basis", "cost_basis_source", "cost_basis_locked", "updated_at")
      origin = holdings.find { |holding| holding.id == expected.fetch("id") }
      identity = origin&.attributes&.slice(*expected.keys)&.merge("date" => origin.date.iso8601)
      opening_cost = CoinbaseAccount::BasisProjector.manual_opening_cost(opening)
      unless opening_cost && anchor["opening_sha256"] == CoinbaseAccount::ActivityHistory.digest(opening) &&
          opening["kind"] == CoinbaseAccount::BasisProjector::ANCHOR_ORIGIN && opening["asset"] == route.asset && opening["currency"] == route.currency &&
          opening["source_wallets"] == history.wallets.transform_values(&:first) && opening["source_events"] == history.anchor_evidence(cutoff) &&
          cutoff <= Time.current && origin&.account_provider_id == route.link_id && identity == expected && origin.qty.to_s("F") == anchor["origin_quantity"]
        raise Unavailable, "Coinbase closed history manual basis anchor drifted"
      end
      [ cutoff, opening_cost ]
    end

    def forward_basis_event?(event)
      %w[staking_reward interest].include?(event.type) || (%w[buy sell advanced_trade_fill].include?(event.type) && event.verified_settlement)
    end

    def acquisition_cost(event, currency, fx)
      cost = event.economic_acquisition_cost
      return cost if cost.nil? || cost.zero? || event.currency == currency

      cost * fx.fetch([ event.currency, currency, event.date.iso8601 ])
    end

    def publish(account, route, holdings, security_id, quantities, quotes, bases)
      currency = route.currency
      existing = holdings.select { |h| h.security_id == security_id && h.currency == currency }.index_by(&:date)
      values = {}
      rows = quantities.filter_map do |date, qty|
        price = qty.zero? ? 0 : quotes.fetch(date)
        amount = values[date] = (qty * price).round(4)
        next if observation?(existing[date])

        basis = qty.positive? ? bases[date] : nil
        { account_id: account.id, security_id: security_id, date: date, currency: currency, qty: qty,
          price: price, amount: amount, cost_basis: basis, cost_basis_source: ("calculated" if basis) }
      end
      # A unique-key collision with a native/manual observation is expected.
      # Leave the row intact; balances consume the derived values, not holdings.
      rows.each_slice(2_000) { |batch| Holding.upsert_all(batch, unique_by: %i[account_id security_id date currency]) }
      published = account.holdings.where(security_id: security_id, currency: currency, date: rows.pluck(:date))
      stale_ids = existing.values.reject { |h| observation?(h) || quantities.key?(h.date) }.map(&:id)
      account.holdings.where(id: stale_ids).delete_all if stale_ids.any?

      # The current observation was written by the parent. Never roll an older
      # undated poll forward or use the live amount to seed closed days.
      current = existing[@today]
      values[@today] = current.amount if current&.account_provider_id == route.link_id
      first = [ values.keys.min, account.entries.where(entryable_type: "Valuation").minimum(:date) ].compact.min
      last = values.key?(@today) ? @today : @today.prev_day
      # Remove stale derived balances, not the valuation or holding observations.
      # Otherwise the balance reader can carry forward unsupported reverse history.
      cached_balances = account.balances.where(currency: currency)
      unless first && first <= last
        cached_balances.delete_all
        return published
      end
      cached_balances.where.not(date: first..last).delete_all

      previous = 0.to_d
      (first..last).each_slice(2_000) do |days|
        balances = days.map do |date|
          value = values.fetch(date, 0.to_d)
          row = { account_id: account.id, date: date, currency: currency, balance: value, cash_balance: 0,
            start_cash_balance: 0, start_non_cash_balance: previous, net_market_flows: value - previous,
            cash_inflows: 0, cash_outflows: 0, non_cash_inflows: 0, non_cash_outflows: 0,
            cash_adjustments: 0, non_cash_adjustments: 0, flows_factor: 1 }
          previous = value
          row
        end
        Balance.upsert_all(balances, unique_by: %i[account_id date currency])
      end
      account.holdings.reset
      account.balances.reset
      published
    end

    def observation?(holding)
      holding && (holding.account_provider_id || holding.provider_security_id || holding.external_id || holding.cost_basis_locked? ||
        holding.security_locked? || holding.cost_basis_source == "manual" || (holding.cost_basis && holding.cost_basis_source.nil?))
    end
end
