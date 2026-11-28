# Publishes a current view of a dedicated Trade Republic wallet. Broker
# observations and the immutable ledger are inputs, not materialization targets.
class TradeRepublicAccount::BalanceMaterializer
  class Route
    ERROR = "Trade Republic wallet routing changed during refresh".freeze

    def initialize(providers)
      @providers = providers
      @links = current_links
      @wallets = Account.where(id: @links.values.map(&:last)).order(:id).to_a
      @identity = identity
    end

    # AccountProvider mutations and native account lifecycle changes take the
    # native account lock before touching the link. Lock and verify the exact
    # link rows, not merely the account reached through a cached association.
    def lock!
      @wallets.each(&:lock!)
      @providers.each(&:lock!)
      AccountProvider.where(id: @links.values.map(&:first)).order(:id).lock.pluck(:id)
      verify!
    rescue ActiveRecord::RecordNotFound
      self.class.changed!
    end

    def verify!
      self.class.changed! unless @links == current_links && @identity == identity
    end

    def self.changed!
      raise Provider::TradeRepublicClient::ProviderUnavailable, ERROR
    end

    private
      def current_links
        AccountProvider.uncached do
          scope = AccountProvider.where(provider_type: "TradeRepublicAccount", provider_id: @providers.map(&:id)).order(:id)
          scope.pluck(:provider_id, :id, :provider_type, :account_id).to_h { |provider_id, *link| [ provider_id, link ] }
        end
      end

      def identity
        [ @providers.map { |p| [ p.id, p.trade_republic_item_id, p.kind, p.trade_republic_account_id, p.currency ] },
          @wallets.map { |w| [ w.id, w.family_id, w.status, w.accountable_type, w.accountable_id, w.currency, w.plaid_account_id, w.simplefin_account_id ] } ]
      end
  end

  # The broker cache and nondedicated wallets cannot substitute a partial sum
  # for a portfolio total. They can use an entirely priced broker observation
  # in the wallet currency, without relabeling legacy or carried-forward marks.
  def self.broker_positions_value(positions, currency:, now: Time.current)
    return unless positions.is_a?(Array)

    positions.sum(BigDecimal("0")) do |row|
      return unless row.is_a?(Hash)

      qty = BigDecimal(row["quantity"].to_s, exception: false)
      return unless qty&.finite? && !qty.negative?
      next BigDecimal("0") if qty.zero?

      price = BigDecimal(row["price"].to_s, exception: false)
      return unless price&.finite? && price.positive? && row["isin"].present? &&
        currency.present? && row["price_currency"] == currency && !row["price_carried_forward"] &&
        %w[ticker market_value].include?(row["price_source"])

      observed = row["price_observed_at"].to_s
      return unless observed.match?(/(?:Z|[+-]\d{2}:?\d{2})\z/) && Time.iso8601(observed) <= now

      qty * price
    end
  rescue ArgumentError, RangeError
    nil
  end

  def initialize(account)
    @account = account
  end

  # Include snapshot-only positions and pending buys in the standard import.
  # These are fetch hints; publication re-reads the committed inputs under lock.
  def each_market_data_account(pending_trades: nil)
    provider = @account.provider_account_for("TradeRepublicAccount")
    Route.changed! unless provider&.positions_valued?

    providers = position_providers(provider)
    @preflight = [ provider, providers, Route.new(providers) ]
    @wallets = linked_wallets(providers)
    validate_routing!(provider)
    bootstrap_portfolio!
    rows = prepare_positions(providers) || {}
    pending = Hash.new { |hash, key| hash[key] = [] }
    each_pending_trade(rows, pending_trades || {}) do |target, row, trade|
      pending[target] << [ row, trade.fetch(:date) ] if trade.fetch(:quantity).positive?
    end
    @wallets.each do |wallet_provider, wallet|
      positions = positive_positions_for(wallet_provider, rows)
      dated_positions = positions.map { |row| [ row, baseline_date(row) ] } + pending.fetch(wallet_provider, [])
      dates = dated_positions.map { |row, date| [ effective_security_id(wallet_provider, row), date ] }
      windows = dates.group_by(&:first).transform_values do |observations|
        Security::Price::ImportWindows::Window.new(start_date: observations.map(&:last).min, end_date: @date)
      end
      fx_dates = dated_positions.map(&:first).uniq.flat_map do |row|
        id = effective_security_id(wallet_provider, row)
        [ broker_mark(row), *legacy_marks(id, wallet.currency, plan_fx: true) ].compact.filter_map do |_, from, date, _|
          [ from, date ] unless stored_rate(from, wallet.currency, date)
        end
      end.uniq
      yield wallet, windows, fx_dates
    end
  end

  def materialize_balances
    provider, providers, route = @preflight || begin
      current = @account.provider_account_for("TradeRepublicAccount")
      return unless current&.positions_valued?
      sources = position_providers(current)
      [ current, sources, Route.new(sources) ]
    end

    ActiveRecord::Base.transaction(requires_new: true) do
      route.lock!
      unless @account.provider_account_for("TradeRepublicAccount") == provider && position_providers(provider) == providers
        Route.changed!
      end
      @wallets = linked_wallets(providers)
      validate_routing!(provider)
      bootstrap_portfolio!

      # Check original copies before broker activity reconciliation can overwrite
      # or remove one. A local refresh can only replay the committed ledger.
      baseline = prepare_positions(providers, verify_copies_only: true)
      if block_given?
        yield
      elsif baseline
        each_pending_trade(baseline, local_pending_trades(baseline)) do
          unavailable!("Trade Republic execution awaits broker activity processing")
        end
      end
      rows = prepare_positions(providers)
      unavailable!("No complete or previously published Trade Republic position baseline") unless rows
      # Resolve ownership and mark every positive position before either wallet changes.
      plans = @wallets.to_h do |p, wallet|
        positions = positive_positions_for(p, rows).map do |row|
          id = effective_security_id(p, row)
          [ id, marked_position(row, id, wallet.currency) ]
        end
        unavailable!("Multiple Trade Republic positions resolve to one holding") if positions.to_h.size != positions.size
        [ p, positions.to_h ]
      end
      ensure_current_date!
      plans.each { |p, positions| publish!(p, positions) }
      ensure_current_date!
      route.verify!
      true
    end
  end

  private
    def position_providers(provider)
      @portfolio = provider.portfolio? ? provider : provider.sibling("portfolio")
      @crypto = provider.crypto? ? provider : provider.sibling("crypto")
      unavailable!("No Trade Republic portfolio observation source") unless @portfolio

      [ @portfolio, @crypto ].compact
    end

    def linked_wallets(providers)
      providers.filter_map do |provider|
        wallet = provider.usable_account
        [ provider, wallet ] if wallet
      end.to_h
    end

    def validate_routing!(provider)
      unless @wallets[provider]&.id == @account.id &&
          @wallets.keys.all?(&:positions_valued?) &&
          !(@wallets.key?(@crypto) && @crypto.crypto_split_blocked?(@portfolio))
        unavailable!("Trade Republic wallet routing requires dedicated linked accounts")
      end
    end

    def bootstrap_portfolio!
      return if @portfolio.position_snapshot.to_h["version"] || !@portfolio.holdings_snapshot_complete?

      TradeRepublicAccount::HoldingsProcessor.new(@portfolio).capture_positions!(only_if_missing: true)
    end

    def prepare_positions(providers, now: Time.current, verify_copies_only: false)
      @now = now
      @date = @now.to_date
      @tickers = {}
      @splits = {}
      @holding_identities = {}
      @states = providers.index_with { |p| TradeRepublicAccount::PositionState.new(p).data }
      @split_crypto = @wallets.key?(@crypto)
      source_state = @states.fetch(@portfolio)
      @complete_at = timestamp(source_state["complete_observed_at"])
      @all_complete_at = timestamp(source_state["all_positions_observed_at"])
      @fallbacks = @wallets.keys.index_with { |p| legacy_baseline(p) }
      return if !@complete_at && @fallbacks.values.all?(&:empty?)

      position_rows.tap { |rows| replay_trades!(rows, verify_copies_only: verify_copies_only) }
    end

    def positive_positions_for(provider, rows)
      rows.values.select { |row| destination(row) == provider && row.fetch(:qty).positive? }.each do |row|
        next unless provider.crypto? && @wallets.key?(@portfolio)

        original = holding_identity(@portfolio, row)
        if original&.qty&.positive? && (original.security_locked? || original.cost_basis_locked?)
          unavailable!("Cannot route locked Trade Republic holding #{original.id} from Portfolio to Crypto")
        end
      end
    end

    def owned_holdings(provider)
      @wallets.fetch(provider).holdings.where(account_provider_id: provider.account_provider.id, date: ..@date)
    end

    def latest_holdings(provider)
      scope = owned_holdings(provider)
      scope.where(date: scope.maximum(:date)).to_a
    end

    def provider_security_id(holding)
      holding.provider_security_id || holding.security_id
    end

    # Resolve the provider instrument independently from the holding's user
    # mapping. Only provider-owned rows are evidence; neither a ticker match
    # nor a shared unique key gives us ownership of a manual holding.
    def holding_identity(provider, row)
      @holding_identities.fetch([ provider, row.fetch(:id) ]) do |key|
        id = row.fetch(:id)
        ids = [ id ]
        if row.fetch(:crypto)
          ids |= Security.where(ticker: [ row[:isin], row.fetch(:key) ].compact).pluck(:id)
        end
        scope = owned_holdings(provider).where(currency: @wallets.fetch(provider).currency)
        candidates = scope.where(provider_security_id: ids).or(scope.where(provider_security_id: nil, security_id: id))
        latest = candidates.where(date: candidates.maximum(:date)).to_a
        unavailable!("Ambiguous Trade Republic holding ownership for #{id}") if latest.many?
        @holding_identities[key] = latest.first
      end
    end

    def effective_security_id(provider, row)
      retained = holding_identity(provider, row)
      retained&.security_locked? ? retained.security_id : row.fetch(:id)
    end

    def legacy_baseline(provider)
      return {} if @complete_at

      state = @states.fetch(provider)
      return state.fetch("fallback_positions") if state.key?("fallback_positions")

      positions = latest_holdings(provider).reject { |holding| holding.qty.zero? }.map do |holding|
        [ provider_security_id(holding), { "qty" => holding.qty.to_s("F"), "date" => holding.date.iso8601 } ]
      end
      unavailable!("Ambiguous Trade Republic legacy position baseline") if positions.to_h.size != positions.size
      positions.to_h
    end

    def position_rows
      rows = {}
      @isins_by_security = @states.values.flat_map { |state| state.fetch("positions", {}).to_a }
        .filter_map { |id, row| [ id, row["isin"] ] if row["isin"].present? }.to_h
      @states.each do |provider, state|
        state.fetch("positions", {}).each do |id, row|
          at = timestamp(row.fetch("observed_at"))
          next if @all_complete_at && at < @all_complete_at

          candidate = identity(id, isin: row["isin"], crypto: row["crypto"] || provider.crypto?).merge(
            qty: BigDecimal(row.fetch("qty")), at: at, mark: row, absent: row["absent"] == true
          )
          key = candidate.fetch(:key)
          previous = rows[key]
          if !previous || at > previous[:at] || (at == previous[:at] && previous[:absent] && !candidate[:absent])
            rows[key] = candidate
          end
        end
      end
      @fallbacks.each do |provider, fallback|
        fallback.each do |id, row|
          candidate = identity(id, crypto: provider.crypto?).merge(qty: BigDecimal(row.fetch("qty")), date: Date.iso8601(row.fetch("date")))
          rows[candidate.fetch(:key)] ||= candidate
        end
      end
      rows
    end

    def identity(id, isin: nil, crypto: false)
      ticker = @tickers.fetch(id) { @tickers[id] = Security.where(id: id).pick(:ticker).to_s }
      isin = isin.to_s.strip.upcase.presence
      isin ||= @isins_by_security[id]
      isin ||= ticker if TradeRepublicAccount.crypto_isin?(ticker)
      # Legacy state only had a security ID. A published holding's recorded
      # provider symbol or a stored trade can still identify the same position.
      coin = isin.to_s[TradeRepublicAccount::DataHelpers::CRYPTO_ISIN_PATTERN, 1] || ticker[/\ACRYPTO:(.+)\z/, 1]
      { id: id, isin: isin, key: coin ? "CRYPTO:#{coin}" : (isin || id), crypto: crypto || TradeRepublicAccount.crypto_isin?(isin) || coin.present? }
    end

    def destination(row)
      row.fetch(:crypto) && @split_crypto ? @crypto : @portfolio
    end

    def local_pending_trades(rows)
      return {} if @portfolio.raw_timeline_payload.blank?

      since = (rows.values.map { |row| baseline_date(row) } + [ @complete_at&.in_time_zone&.to_date ]).compact.min
      return {} unless since

      # A retained trade in either position wallet is already available to the
      # replay. Do not amend or relocate it during a local-only refresh.
      imported_ids = @wallets.values.flat_map do |wallet|
        wallet.entries.where(source: "trade_republic", entryable_type: "Trade").pluck(:external_id)
      end.to_set
      @wallets.keys.index_with do |provider|
        TradeRepublicAccount::Processor.pending_trades(provider, since: since, imported_ids: imported_ids)
      end
    end

    def each_pending_trade(rows, pending_trades)
      by_security = rows.values.index_by { |row| row.fetch(:id) }
      pending_trades.each do |provider, trades|
        trades.each do |trade|
          next if trade[:date] > @date

          id = trade.fetch(:security).id
          event = trade.fetch(:event)
          candidate = identity(id, isin: event.dig(:detail, :isin), crypto: provider.crypto?)
          row = rows[candidate.fetch(:key)] || by_security[id]
          row ||= candidate.merge(at: @complete_at) if @complete_at
          next unless row && after_observation?(trade[:date], execution_time(event[:timestamp]), row, event[:id])

          target = destination(row)
          next unless @wallets.key?(target)
          yield target, row, trade
        end
      end
    end

    def replay_trades!(rows, verify_copies_only:)
      by_security = rows.values.index_by { |row| row.fetch(:id) }
      first = (rows.values.map { |row| baseline_date(row) } + [ @complete_at&.in_time_zone&.to_date ]).compact.min
      return if !first || (verify_copies_only && !@split_crypto)

      times = timeline_times
      copies = Hash.new { |hash, key| hash[key] = [] }
      ledger = []
      eligible = []
      trades = Hash.new { |hash, key| hash[key] = [] }
      @wallets.sort_by { |provider, _wallet| provider.crypto? ? 0 : 1 }.each do |provider, wallet|
        scope = wallet.entries.where(source: "trade_republic", entryable_type: "Trade")
        # A mismatched date on one copy must not hide it from conflict checks.
        scope = scope.where(date: first..@date) unless @split_crypto
        scope.includes(:entryable).order(:date, :id).each do |entry|
          trade = entry.entryable
          metadata = trade.extra.to_h.fetch("trade_republic", {})
          candidate = identity(trade.security_id, isin: metadata["isin"], crypto: provider.crypto?)
          event_id = (metadata["event_id"].presence || entry.external_id.to_s[/\Atrade_republic_event_(.+)\z/, 1])&.to_s
          copies[event_id] << trade_facts(entry, candidate, metadata) if event_id
          if metadata.key?("executed_at")
            # An invalid retained value is a contradiction, not a legacy absence.
            times[event_id || entry.id] << (execution_time(metadata["executed_at"]) || :invalid)
          end
          next if trade.qty.zero? || !entry.date.between?(first, @date)
          ledger << [ entry, candidate, event_id ]
        end
      end

      ledger.each do |entry, candidate, event_id|
        row = rows[candidate.fetch(:key)] || by_security[candidate.fetch(:id)]
        absent = row.nil?
        if absent
          next unless @complete_at # Partial membership says nothing about unseen securities.
          row = candidate.merge(qty: BigDecimal("0"), at: @complete_at)
        end
        next if entry.date < baseline_date(row)
        identity = event_id || entry.id
        witnesses = times[identity]
        if witnesses.many? || witnesses.include?(:invalid)
          malformed!("Conflicting Trade Republic execution time for #{identity}")
        end
        executed_at = witnesses.first
        next unless after_observation?(entry.date, executed_at, row, identity)
        if absent
          rows[row.fetch(:key)] = row
          by_security[candidate.fetch(:id)] = row
        end
        eligible << [ event_id, row.fetch(:key), entry, executed_at ]
      end

      seen = Set.new
      eligible.each do |event_id, key, entry, executed_at|
        if event_id
          next unless seen.add?(event_id)
          malformed!("Conflicting Trade Republic trade copies for #{event_id}") if copies.fetch(event_id).uniq.many?
        end
        trades[key] << [ entry.date, 1, executed_at || entry.date.to_time.utc, entry.id, entry.entryable.qty ] unless verify_copies_only
      end
      return if verify_copies_only

      effective_ids = rows.transform_values do |row|
        provider = destination(row)
        @wallets.key?(provider) ? effective_security_id(provider, row) : row.fetch(:id)
      end
      @splits = Security::Split.where(security_id: effective_ids.values, ex_date: ..@date).order(:ex_date).group_by(&:security_id)
      rows.each_value do |row|
        effective_id = effective_ids.fetch(row.fetch(:key))
        split_events = @splits.fetch(effective_id, []).filter_map do |split|
          [ split.ex_date, 0, nil, nil, split.ratio ] if baseline_date(row) && split.ex_date > baseline_date(row)
        end
        (split_events + trades.fetch(row.fetch(:key), [])).sort_by { |event| event.first(4) }.each do |_, kind, _, _, value|
          row[:qty] = kind.zero? ? Security::Split.scale(row[:qty], value) : row[:qty] + value
        end
        malformed!("Trade Republic position became negative after replay") if row[:qty].negative?
      end
    end

    def trade_facts(entry, candidate, metadata)
      trade = entry.entryable
      [ candidate.fetch(:key), trade.security_id, entry.date, entry.currency, entry.amount,
        trade.qty, trade.price, trade.currency, trade.fee, fee_fact(metadata["fees"]), fee_fact(metadata["taxes"]) ]
    end

    def fee_fact(value)
      number = BigDecimal(value.to_s, exception: false)
      return number.abs.nonzero? if number&.finite?
      value.presence
    end

    def baseline_date(row)
      row[:at]&.in_time_zone&.to_date || row[:date]
    end

    def after_observation?(date, executed_at, row, event_id)
      observed_date = baseline_date(row)
      return false if date < observed_date
      if executed_at && executed_at.in_time_zone.to_date != date
        malformed!("Trade Republic execution time disagrees with the ledger date for #{event_id}")
      end
      return false if executed_at && executed_at > @now
      return true if date > observed_date
      return false unless row[:at] # A date-only legacy baseline closes that day.
      unavailable!("Ambiguous Trade Republic execution time for #{event_id}") unless executed_at
      executed_at > row[:at]
    end

    def timeline_times
      Array(@portfolio.raw_timeline_payload).each_with_object(Hash.new { |times, id| times[id] = Set.new }) do |event, times|
        next unless event.is_a?(Hash) && event["id"].present?
        next if Provider::TradeRepublicTimelineEvent.lifecycle_blocks_import?(event)
        at = execution_time(event["timestamp"])
        times[event["id"].to_s] << at if at
      end
    end

    def execution_time(value)
      TradeRepublicAccount::ActivitiesProcessor.execution_time(value)
    end

    def timestamp(value)
      Time.iso8601(value).utc if value.is_a?(String) && value.match?(/(?:Z|[+-]\d{2}:?\d{2})\z/)
    rescue ArgumentError
      nil
    end

    def broker_mark(row)
      quote = row[:mark].to_h
      broker_at = timestamp(quote["price_observed_at"])
      broker_date = broker_at&.in_time_zone&.to_date
      broker_price = positive_decimal(quote["price"])
      [ broker_price, quote["currency"], broker_date, quote["price_source"].presence || "broker" ] if
        broker_price && quote["currency"].present? && broker_date && broker_date <= @date && broker_at <= @now
    end

    def marked_position(row, id, currency)
      broker = broker_mark(row)
      broker_rate = stored_rate(broker[1], currency, broker[2]) if broker
      mark = market_mark(id, currency) || [ (broker if broker_rate), legacy_mark(id, currency) ].compact.max_by { |candidate| candidate[2] }
      if !mark && broker
        raise Money::ConversionError.new(from_currency: broker[1], to_currency: currency, date: broker[2])
      end
      unavailable!("No usable mark for positive Trade Republic position #{id}") unless mark

      price, from, date, source = mark
      source_price = price
      @splits.fetch(id, []).each do |split|
        price = price * split.denominator / split.numerator if split.ex_date > date
      end
      price = convert(price, from: from, to: currency, date: date)
      {
        "provider_security_id" => row.fetch(:id),
        "qty" => row.fetch(:qty).to_s("F"), "price" => price.to_s("F"), "currency" => currency,
        "price_date" => date.iso8601, "price_source" => source,
        "source_price" => source_price.to_s("F"), "source_currency" => from,
        "stale" => date < @date || %w[legacy market_provisional].include?(source) ||
          (mark.equal?(broker) && row[:mark]["price_carried_forward"] == true)
      }
    end

    def market_mark(id, currency)
      quotes = Security::Price.where(security_id: id, date: ..@date).where("price > 0 AND price < 'Infinity'::numeric")
      # A foreign quote can displace a fallback only with stored, prior-only FX.
      market = with_usable_fx(quotes, currency)
        .order(date: :desc, provisional: :asc)
        .order(Arel.sql("CASE WHEN currency = ? THEN 0 ELSE 1 END", currency), :currency).first
      [ market.price, market.currency, market.date, market.provisional? ? "market_provisional" : "market" ] if market
    end

    def legacy_mark(id, currency)
      legacy_marks(id, currency).select { |mark| stored_rate(mark[1], currency, mark[2]) }.max_by { |mark| mark[2] }
    end

    def legacy_marks(id, currency, plan_fx: false)
      @wallets.flat_map do |provider, wallet|
        scope = wallet.holdings.where(security_id: id, account_provider_id: provider.account_provider.id, date: ..@date)
        # Do not make a prior publication its own input, or refresh the date of
        # an old mark by reading back its current holding.
        state = @states.fetch(provider)
        published_date = state["published_date"]
        scope = scope.where(date: ...Date.iso8601(published_date)) if published_date
        scope = scope.where("price > 0 AND price < 'Infinity'::numeric")
        rows = if plan_fx
          # Each mark has its own prior-only FX window. A newer mark in the
          # same currency can be unusable without disqualifying the older one.
          scope.where.not(currency: currency).select(:price, :currency, :date).order(date: :desc)
        else
          [ with_usable_fx(scope, currency).order(date: :desc)
            .order(Arel.sql("CASE WHEN currency = ? THEN 0 ELSE 1 END", currency), :currency).first ].compact
        end
        prior = state.dig("published_positions", id)
        retained = if prior&.fetch("price_source", nil) == "legacy" && (price = positive_decimal(prior["source_price"]))
          [ price, prior.fetch("source_currency"), Date.iso8601(prior.fetch("price_date")), "legacy" ]
        end
        rows.map { |row| [ row.price, row.currency, row.date, "legacy" ] } + [ retained ].compact
      end.select { |mark| mark[2] <= @date }
    end

    def positive_decimal(value)
      number = BigDecimal(value.to_s, exception: false)
      number if number&.finite? && number.positive?
    end

    def usable_fx
      ExchangeRate.where("rate > 0 AND rate < 'Infinity'::numeric")
    end

    def with_usable_fx(scope, currency)
      table = scope.klass.quoted_table_name
      rates = usable_fx.where(to_currency: currency)
        .where("exchange_rates.from_currency = #{table}.currency")
        .where("exchange_rates.date BETWEEN #{table}.date - 5 AND #{table}.date")
      scope.where(currency: currency).or(scope.where(rates.arel.exists))
    end

    def stored_rate(from, to, date)
      return 1 if from == to

      usable_fx.where(from_currency: from, to_currency: to, date: (date - 5)..date).order(date: :desc).pick(:rate)
    end

    def convert(price, from:, to:, date:)
      rate = stored_rate(from, to, date)
      raise Money::ConversionError.new(from_currency: from, to_currency: to, date: date) unless rate
      price * rate
    end

    def publish!(provider, positions)
      wallet = @wallets.fetch(provider)
      provider_id = provider.account_provider.id
      current = wallet.holdings.where(date: @date).index_by { |holding| [ holding.security_id, holding.currency ] }
      prior = latest_holdings(provider)
      holding_ids = positions.map do |id, mark|
        source_id = mark.fetch("provider_security_id")
        old = @holding_identities.fetch([ provider, source_id ])
        key = [ id, wallet.currency ]
        holding = current.delete(key)
        if holding && (holding.account_provider_id != provider_id || holding.id != old&.id)
          unavailable!("Trade Republic cannot claim holding #{holding.id} for #{source_id}")
        end
        holding ||= wallet.holdings.build(
          security_id: id, date: @date, currency: wallet.currency, account_provider_id: provider_id,
          provider_security_id: old&.security_locked? ? provider_security_id(old) : source_id
        )
        if holding.new_record? && old
          holding.security_locked = old.security_locked?
          holding.assign_attributes(old.slice(:cost_basis, :cost_basis_source, :cost_basis_locked)) if old.cost_basis_locked?
        end
        qty = BigDecimal(mark.fetch("qty"))
        price = BigDecimal(mark.fetch("price"))
        holding.update!(qty: qty, price: price, amount: qty * price)
        mark["provider_security_id"] = provider_security_id(holding)
        holding.id
      end
      # Write zeroes only for our own holdings. An unrelated manual row is
      # neither a closing signal nor a replacement target.
      remaining = (prior + current.values).uniq { |holding| [ holding.security_id, holding.currency ] }
      remaining.each do |old|
        next unless old.account_provider_id == provider_id
        next if old.currency == wallet.currency && positions.key?(old.security_id)
        next if old.qty.zero? && old.date != @date

        current_row = current[[ old.security_id, old.currency ]]
        next if current_row && current_row.account_provider_id != provider_id

        holding = current_row || wallet.holdings.build(old.slice(:security_id, :currency, :provider_security_id, :security_locked,
          :cost_basis, :cost_basis_locked, :cost_basis_source).merge(date: @date, account_provider_id: provider_id))
        holding.update!(qty: 0, price: 0, amount: 0) if holding.new_record? || !holding.qty.zero?
      end
      persisted = wallet.holdings.where(date: @date, currency: wallet.currency, id: holding_ids).to_a
      unless persisted.size == positions.size && persisted.all? { |holding| holding.qty.positive? }
        malformed!("Trade Republic quantity cannot be represented by the current holdings schema")
      end
      # Bind the publication to the actual native rows after the DB applies
      # decimal scales. Summing before per-row rounding can misstate balance.
      published = persisted.to_h do |holding|
        [ holding.security_id, positions.fetch(holding.security_id).merge(
          "holding_id" => holding.id, "qty" => holding.qty.to_s("F"), "price" => holding.price.to_s("F"),
          "amount" => holding.amount.to_s("F"), "currency" => holding.currency
        ) ]
      end
      publish_balance!(wallet, persisted.sum(&:amount))
      partial = @all_complete_at.nil? || timestamp(@states.fetch(@portfolio)["observed_at"]) != @all_complete_at
      status = positions.values.any? { |row| row.fetch("stale") } ? "stale" : "current"
      TradeRepublicAccount::PositionState.new(provider).record_publication!(
        date: @date, positions: published, status: status, partial: partial, fallback_positions: @fallbacks.fetch(provider)
      )
    end

    def publish_balance!(wallet, total)
      balances = wallet.balances.where(currency: wallet.currency)
      today = balances.find_or_initialize_by(date: @date)
      previous = balances.where(date: ...@date).order(date: :desc).first
      # Keep any recorded same-day flow breakdown; only value and the residual
      # adjustment change. The ledger and every other day's balance stay put.
      start_non_cash = previous&.end_non_cash_balance || 0
      cash_flow = ((today.cash_inflows || 0) - (today.cash_outflows || 0)) * today.flows_factor
      non_cash_flow = ((today.non_cash_inflows || 0) - (today.non_cash_outflows || 0)) * today.flows_factor
      today.update!(balance: total, cash_balance: 0, start_cash_balance: 0, start_non_cash_balance: start_non_cash,
        cash_adjustments: -cash_flow, net_market_flows: total - start_non_cash - non_cash_flow - today.non_cash_adjustments)
      wallet.update!(balance: total, cash_balance: 0)
    end

    def unavailable!(message)
      raise Provider::TradeRepublicClient::ProviderUnavailable, message
    end

    def malformed!(message)
      raise Provider::TradeRepublicClient::MalformedResponse, message
    end

    def ensure_current_date!
      unavailable!("Trade Republic publication day changed during refresh") unless @date == Date.current
    end
end
