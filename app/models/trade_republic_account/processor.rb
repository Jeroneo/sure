class TradeRepublicAccount::Processor
  # Broker activity replay is not a security migration. In particular do not
  # rematch bonds or crypto history when a different current listing is found.
  module ActivitySecurityResolution
    include TradeRepublicAccount::HoldingsProcessor::CryptoPositionSecurity

    private

      def cached_exchange_security(symbol, mic, _name)
        exchange_securities[[ symbol, mic ]] || Security.find_by_ticker_and_exchange(ticker: symbol, exchange_operating_mic: mic)
      end

      def rematch_account_from_isin!(isin, security)
        super unless @trade_republic_account.positions_valued?
      end

      def import_order_execution(event, detail, external_id, date, **options)
        isin = detail[:isin].to_s
        if crypto_symbol_for_isin(isin) || Provider::TradeRepublicClient.bond?(detail) ||
            Provider::TradeRepublicClient.bond_placeholder_listing?(detail[:symbol], detail[:exchange_slug])
          @retained_trade_security = account.entries.find_by(external_id: external_id, source: "trade_republic", entryable_type: "Trade")&.entryable&.security
        end
        super
      ensure
        @retained_trade_security = nil
      end

      def resolve_security(isin, name, **listing)
        return @retained_trade_security if @retained_trade_security
        return super unless crypto_symbol_for_isin(isin)

        crypto_position_security(isin, name) || resolve_offline_isin_security(isin, name)
      end
  end
  private_constant :ActivitySecurityResolution

  # Use the activity importer's own routing, normalization and security
  # resolution, but collect trade arguments instead of writing ledger rows.
  class PendingTrades < TradeRepublicAccount::ActivitiesProcessor
    include ActivitySecurityResolution

    def plan(since: nil, imported_ids: [])
      @trades = []
      timeline_events.each do |raw|
        next unless raw.is_a?(Hash)
        event = raw.with_indifferent_access
        date = parse_date(event[:timestamp]) if since
        next if since && (!date || date < since)
        next if imported_ids.include?("trade_republic_event_#{event[:id]}")
        next unless importable_timeline_event?(event) && processable_event?(event)
        next unless event_category(event) == CATEGORY_ORDER_EXECUTION ||
          broker_funded_trade_event?(event) || round_up_event?(event[:eventType].to_s)

        process_event(event)
      end
      @trades
    end

    private
      def persist_order_trade!(event, _detail, **trade)
        @trades << trade.merge(event: event)
      end
  end
  private_constant :PendingTrades

  def self.pending_trades(provider, exchange_securities: {}, **filters)
    PendingTrades.new(provider, exchange_securities: exchange_securities).plan(**filters)
  end

  attr_reader :trade_republic_account

  def initialize(trade_republic_account, exchange_securities: nil)
    @trade_republic_account = trade_republic_account
    @exchange_securities = exchange_securities
  end

  def position_group(include_mixed: false)
    return [] unless trade_republic_account.holds_securities? && trade_republic_account.usable_account

    sibling = trade_republic_account.sibling(trade_republic_account.crypto? ? "portfolio" : "crypto")
    providers = [ trade_republic_account, sibling ].compact.select(&:usable_account)
    return [] unless include_mixed || providers.any?(&:positions_valued?)

    providers.sort_by { |provider| provider.portfolio? ? 0 : 1 }
  end

  def process(cash: nil, expected_position_ids: nil)
    group = position_group(include_mixed: true)
    unavailable_routing! if expected_position_ids && group.map(&:id) != expected_position_ids
    if group.any?
      return publish_position_accounts(group, cash: cash) if group.any?(&:positions_valued?)

      return publish_mixed_accounts(group, cash: cash)
    end
    return unless trade_republic_account.cash? && account.present?

    exchange_securities = @exchange_securities || TradeRepublicAccount::SecurityPrefetcher.new(trade_republic_account).prefetch

    ActiveRecord::Base.transaction(requires_new: true) { publish_legacy_account!(exchange_securities, strict_holdings: false) }

    ActiveRecord.after_all_transactions_commit { account.broadcast_sync_complete }
  end

  protected
    def publish_legacy_account!(exchange_securities, strict_holdings:)
      update_account_balance!
      holdings = TradeRepublicAccount::HoldingsProcessor.new(trade_republic_account, exchange_securities: exchange_securities)
      holdings.process(strict: strict_holdings)
      process_activities(trade_republic_account, exchange_securities)
    end

  private

    def publish_position_accounts(providers, cash:)
      validate_position_group!(providers)
      portfolio, crypto = position_sources(providers)
      route = publication_route(portfolio, crypto, cash)
      prefetched = ([ portfolio ] + providers).compact.uniq.to_h do |provider|
        [ provider.id, prefetch(provider) ]
      end
      # Persist the observation independently of financial publication, so a
      # missing mark leaves the last publication intact and allows a local retry.
      if portfolio
        TradeRepublicAccount::HoldingsProcessor.new(portfolio, exchange_securities: prefetched.fetch(portfolio.id)).capture_positions!
      end
      wallet = trade_republic_account.usable_account
      publisher = TradeRepublicAccount::BalanceMaterializer.new(wallet)
      pending = providers.to_h do |provider|
        [ provider, self.class.pending_trades(provider, exchange_securities: prefetched.fetch(provider.id)) ]
      end
      Account::Syncer.new(wallet).import_trade_republic_market_data(publisher, pending_trades: pending)

      # Network work is finished. Complete both activity phases before
      # publishing either wallet, and roll them back if any mark is unusable.
      with_publication_route(providers, route, cash: cash) do
        validate_position_group!(providers)
        published = publisher.materialize_balances do
          providers.each { |provider| process_activities(provider, prefetched.fetch(provider.id)) }
        end
        unavailable_routing! unless published
      end
    end

    def publish_mixed_accounts(providers, cash:)
      route = publication_route(*position_sources(providers), cash)
      prefetched = providers.to_h { |provider| [ provider.id, prefetch(provider) ] }
      with_publication_route(providers, route, cash: cash) do
        unavailable_routing! if providers.any?(&:positions_valued?)

        providers.each do |provider|
          self.class.new(provider).publish_legacy_account!(prefetched.fetch(provider.id), strict_holdings: true)
        end
      end
    end

    def position_sources(providers)
      %w[portfolio crypto].map { |kind| providers.find { |p| p.kind == kind } || trade_republic_account.sibling(kind) }
    end

    def publication_route(portfolio, crypto, cash)
      unavailable_routing! if cash && (!cash.cash? || !cash.usable_account || cash.trade_republic_item_id != trade_republic_account.trade_republic_item_id)

      TradeRepublicAccount::BalanceMaterializer::Route.new([ portfolio, crypto, cash ].compact)
    end

    def with_publication_route(providers, route, cash:)
      participants = providers + [ cash ].compact
      wallets = ActiveRecord::Base.transaction(requires_new: true) do
        route.lock!
        unless position_group(include_mixed: true) == providers && (!cash || cash.usable_account)
          unavailable_routing!
        end
        yield
        # Cash settlements can touch both reviewed position wallets. A refusal
        # on either side must roll back the entire financial publication.
        self.class.new(cash).publish_legacy_account!({}, strict_holdings: false) if cash
        route.verify!
        participants.map(&:usable_account)
      end
      unavailable_routing! unless wallets
      ActiveRecord.after_all_transactions_commit do
        wallets.each(&:broadcast_sync_complete)
      end
      participants.map(&:id)
    end

    def prefetch(provider)
      (provider == trade_republic_account && @exchange_securities) || TradeRepublicAccount::SecurityPrefetcher.new(provider).prefetch
    end


    def unavailable_routing!
      TradeRepublicAccount::BalanceMaterializer::Route.changed!
    end

    def validate_position_group!(providers)
      return if providers.all?(&:positions_valued?)

      raise Provider::TradeRepublicClient::ProviderUnavailable, "Trade Republic wallet routing requires dedicated linked accounts"
    end

    def process_activities(provider, exchange_securities)
      TradeRepublicAccount::ActivitiesProcessor.new(provider, exchange_securities: exchange_securities)
        .extend(ActivitySecurityResolution).process
    end

    def account
      @account ||= trade_republic_account.current_account
    end

    def update_account_balance!
      if trade_republic_account.positions_valued?
        account.update!(cash_balance: 0, currency: trade_republic_account.currency)
        return
      end

      total_balance = if trade_republic_account.holds_securities?
        # The broker total may be stale, absent, or from before a wallet split.
        # Do not create an anchor or write a subset of holdings on that basis.
        broker_position_balance!
      else
        trade_republic_account.account_balance || 0
      end
      cash_balance = trade_republic_account.cash_balance || 0

      account.assign_attributes(
        balance: total_balance,
        cash_balance: trade_republic_account.cash? ? cash_balance : 0,
        currency: trade_republic_account.currency
      )
      account.save!
      # TradeRepublicItem#schedule_account_syncs syncs the account once every
      # Trade Republic account has been processed. A sync started here would
      # run before the other accounts book their settlements, and then again.
      account.set_current_balance(total_balance, schedule_sync: false)
    end

    def broker_position_balance!
      if trade_republic_account.positions_snapshot_complete?
        value = TradeRepublicAccount::BalanceMaterializer.broker_positions_value(
          trade_republic_account.positions, currency: trade_republic_account.currency
        )
        return value unless value.nil?
      end

      raise Provider::TradeRepublicClient::ProviderUnavailable, "No complete Trade Republic valuation for this wallet"
    end
end
