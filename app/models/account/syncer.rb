class Account::Syncer
  attr_reader :account

  def initialize(account)
    @account = account
  end

  def perform_sync(sync)
    coinbase_history = CoinbaseAccount::PortfolioHistoryMaterializer.for_account(account, sync: sync)
    return coinbase_history.materialize if coinbase_history

    if positions_valued_trade_republic_account
      publisher = TradeRepublicAccount::BalanceMaterializer.new(account)
      import_trade_republic_market_data(publisher)
      publisher.materialize_balances
      return
    end

    Rails.logger.info("Processing balances (#{account.linked? ? 'reverse' : 'forward'})")
    import_market_data
    if account.accountable_type == "Crypto"
      account.with_lock(requires_new: true) do
        # A first link may have committed during the normal market preflight.
        # Do not acquire Coinbase's item/source locks after the account lock.
        if CoinbaseAccount::PortfolioHistoryMaterializer.for_account(account, sync: sync)
          raise Balance::Materializer::OwnershipChanged, "Coinbase ownership changed before generic balance publication"
        end
        materialize_balances(window_start_date: sync.window_start_date)
      end
    else
      materialize_balances(window_start_date: sync.window_start_date)
    end
    apply_provider_balance_overrides
    report_anchor_dated_away_from_holdings
  end

  def perform_post_sync
    return if positions_valued_trade_republic_account

    account.family.auto_match_transfers!(account: account)
  end

  # Shared with broker processing, before either path takes financial locks.
  def import_trade_republic_market_data(publisher, pending_trades: nil)
    publisher.each_market_data_account(pending_trades: pending_trades) do |wallet, windows, fx_dates|
      import_market_data(wallet, importer: TradeRepublicMarketDataImporter.new(wallet, windows, fx_dates))
    end
  end

  private
    def materialize_balances(window_start_date: nil)
      strategy = account.linked? ? :reverse : :forward
      Balance::Materializer.new(account, strategy: strategy, window_start_date: window_start_date).materialize_balances
    end

    def positions_valued_trade_republic_account
      provider_account = account.provider_account_for("TradeRepublicAccount")
      return unless provider_account&.holds_securities?
      return provider_account if provider_account.positions_valued?

      # The mixed side cannot fall through to generic materialization while
      # the other side is managed as part of a dedicated position group.
      sibling = provider_account.sibling(provider_account.crypto? ? "portfolio" : "crypto")
      if provider_account.usable_account && sibling&.positions_valued?
        raise Provider::TradeRepublicClient::ProviderUnavailable, "Trade Republic wallet routing requires dedicated linked accounts"
      end
    end

    # Syncs all the exchange rates + security prices this account needs to display historical chart data
    #
    # This is a *supplemental* sync.  The daily market data sync should have already populated
    # a majority or all of this data, so this is often a no-op.
    #
    # We rescue errors here because if this operation fails, we don't want to fail the entire sync since
    # we have reasonable fallbacks for missing market data.
    def import_market_data(wallet = account, importer: Account::MarketDataImporter.new(wallet))
      importer.import_all
    rescue => e
      Rails.logger.error("Error syncing market data for account #{wallet.id}: #{e.message}")
      Sentry.capture_exception(e)
    end

    # The normal importer derives its windows from holdings and trades. A TR
    # observation can precede both, so extend the windows, not the fetch path.
    class TradeRepublicMarketDataImporter < Account::MarketDataImporter
      def initialize(account, position_windows, fx_dates)
        super(account)
        @position_windows = position_windows
        @fx_dates = fx_dates
      end

      def import_exchange_rates
        super
        @fx_dates.each do |from, date|
          next if ExchangeRate.where(from_currency: from, to_currency: account.currency, date: (date - 5)..date)
            .where("rate > 0 AND rate < 'Infinity'::numeric").exists?

          # The normal importer requests its lookback ending on the mark date.
          # Do not extend this window to today for an aging broker/legacy mark.
          ExchangeRate.import_provider_rates(from: from, to: account.currency, start_date: date, end_date: date)
        end
      end

      private
        def price_windows
          @combined_windows ||= super.merge(@position_windows) do |_, standard, position|
            Security::Price::ImportWindows::Window.new(
              start_date: [ standard.start_date, position.start_date ].min,
              end_date: [ standard.end_date, position.end_date ].max
            )
          end
        end
    end
    private_constant :TradeRepublicMarketDataImporter

    # A provider that dates its holdings itself, but whose balance is anchored
    # on the day of the sync, leaves the two a day apart; the reverse
    # calculator reads the difference as cash, on every day, in the amount of
    # the day's move (#3815 in IBKR, #3874 in Plaid). Nothing fails, so the only
    # place it can show is here, once every provider has written.
    #
    # The log records changes, compared with the account's latest entry from
    # this check: a new or different gap is a warning, a steady one adds
    # nothing, and the dates lining up again is noted, so a gap that later
    # returns is a new finding rather than one already on record.
    def report_anchor_dated_away_from_holdings
      return unless account.linked? && account.has_current_anchor?

      newest_holding = account.holdings.where.not(account_provider_id: nil).order(date: :desc).first
      return if newest_holding.nil?

      holdings_date = newest_holding.date
      anchor_date = account.current_anchor_date
      gap_days = (anchor_date - holdings_date).to_i
      last_gap = last_reported_anchor_gap

      if gap_days.zero?
        return if last_gap.nil? || last_gap.zero?

        record_anchor_gap(newest_holding, anchor_date, holdings_date, 0, level: "info",
                          message: "Balance anchor and newest provider holding are dated alike again")
      else
        return if last_gap == gap_days

        record_anchor_gap(newest_holding, anchor_date, holdings_date, gap_days, level: "warn",
                          message: "Balance anchor dated #{gap_days.abs} day(s) #{gap_days.positive? ? 'after' : 'before'} the newest provider holding")
      end
    rescue => e
      Rails.logger.error("Error checking anchor date for account #{account.id}: #{e.class} - #{e.message}")
      Sentry.capture_exception(e)
    end

    def last_reported_anchor_gap
      DebugLogEntry
        .where(account: account, category: "provider_sync", source: self.class.name)
        .order(created_at: :desc)
        .pick(Arel.sql("metadata->>'gap_days'"))
        &.to_i
    end

    def record_anchor_gap(newest_holding, anchor_date, holdings_date, gap_days, level:, message:)
      account_provider = newest_holding.account_provider

      DebugLogEntry.capture(
        category: "provider_sync",
        level: level,
        message: message,
        source: self.class.name,
        provider_key: account_provider&.provider_type&.delete_suffix("Account")&.underscore,
        account: account,
        account_provider: account_provider,
        family: account.family,
        metadata: { anchor_date: anchor_date.to_s, holdings_date: holdings_date.to_s, gap_days: gap_days }
      )
    end

    def apply_provider_balance_overrides
      return unless account.linked_to?("IbkrAccount")

      ibkr_account = account.account_providers.find_by(provider_type: "IbkrAccount")&.provider
      return unless ibkr_account

      IbkrAccount::HistoricalBalancesSync.new(ibkr_account).sync!
    rescue => e
      Rails.logger.error("Error syncing IBKR historical balances for account #{account.id}: #{e.class} - #{e.message}")
      Sentry.capture_exception(e)
    end
end
