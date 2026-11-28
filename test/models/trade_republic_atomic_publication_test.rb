require "test_helper"

class TradeRepublicAtomicPublicationTest < ActiveSupport::TestCase
  include ProviderTestHelper
  self.use_transactional_tests = false

  setup do
    travel_to Time.utc(2026, 11, 27, 19)
    @family = families(:dylan_family)
    @item = @family.trade_republic_items.create!(name: "Atomic fixture", phone_number: "+491****7890")
    @wallets = []
    @securities = []
    @portfolio = @item.trade_republic_accounts.create!(name: "Portfolio", kind: :portfolio, currency: "EUR")
    @wallet = link(@portfolio, Investment.new)
    @link = @portfolio.account_provider
    @a = security("DE0000001201")
    @b = security("DE0000001202")
    Setting.stubs(:enabled_securities_providers).returns([])
    ExchangeRate.stubs(:provider).returns(nil)
  end

  teardown do
    @route_worker&.kill&.join if @route_worker&.alive?
    @item&.destroy!
    @replacement_item&.destroy!
    @wallets&.each { |wallet| wallet.reload.destroy! }
    @securities&.each(&:destroy!)
    travel_back
  end

  %i[unlink repoint relink replacement].each do |change|
    test "local publication refuses a committed #{change} during actual market preflight" do
      mapped = security("ATOMIC.DE", mapped: true)
      cache([ position(@a, 21, symbol: mapped.ticker, exchange_slug: "XETR") ])
      if change == :replacement
        @replacement_item = @family.trade_republic_items.create!(name: "Replacement fixture", phone_number: "+491****7891")
        replacement = @replacement_item.trade_republic_accounts.create!(name: "Replacement", kind: :portfolio, currency: "EUR",
          holdings_snapshot_complete: true, last_positions_sync: 2.hours.ago, raw_positions_payload: [ position(@b, 88) ])
      end
      destination = native_wallet(Investment.new) if change == :repoint
      before = @wallets.map { |wallet| financial_state(wallet) }
      preflight = false
      market_for(mapped) do
        assert_equal before, @wallets.map { |wallet| financial_state(wallet) }
        other_connection do
          case change
          when :unlink then AccountProvider.find(@link.id).destroy!
          when :repoint then AccountProvider.find(@link.id).update!(account_id: destination.id)
          when :relink
            AccountProvider.find(@link.id).destroy!
            AccountProvider.create!(provider_id: @portfolio.id, provider_type: "TradeRepublicAccount", account_id: @wallet.id)
          when :replacement then AccountProvider.find(@link.id).update!(provider_id: replacement.id)
          end
        end
        route = AccountProvider.find_by(account_id: @wallet.id, provider_type: "TradeRepublicAccount")
        case change
        when :unlink, :repoint then assert_nil route
        when :relink
          assert_equal @portfolio.id, route.provider_id
          assert_not_equal @link.id, route.id
        when :replacement
          assert_equal replacement.id, route.provider_id
          assert_equal @link.id, route.id
        end
        preflight = true
      end

      error = begin
        Account::Syncer.new(@wallet).perform_sync(Sync.new)
        nil
      rescue Provider::TradeRepublicClient::ProviderUnavailable => e
        e
      end
      assert preflight, "must reach the real price fetch before committing the route change"
      assert_equal before, @wallets.map { |wallet| financial_state(wallet) }, "stale publisher changed financial state"
      assert_equal 35, mapped.prices.find_by!(date: Date.current).price
      assert_kind_of Provider::TradeRepublicClient::ProviderUnavailable, error
      assert_match(/routing changed/, error.message)
    end
  end

  test "unchanged local route publishes the actual cold quote without touching the ledger" do
    mapped = security("ATOMIC.DE", mapped: true)
    cache([ position(@a, 21, symbol: mapped.ticker, exchange_slug: "XETR") ])
    market_for(mapped) { assert_empty @wallet.holdings }
    assert_no_difference [ "Entry.count", "Trade.count", "Transfer.count" ] do
      Account::Syncer.new(@wallet).perform_sync(Sync.new)
    end
    assert_equal 70, @wallet.reload.balance
    assert_equal [ @link.id, mapped.id, 2, 70 ], @wallet.current_holdings.sole.attributes.values_at("account_provider_id", "security_id", "qty", "amount")
    assert_equal "market", @portfolio.reload.position_snapshot.dig("published_positions", mapped.id, "price_source")
  end

  test "mixed item refresh rolls back earlier positions and blocks Cash on a native holding collision" do
    cash, cash_wallet = prepare_mixed_refresh
    collision = holding(@wallet, @b, price: 7, owner: nil)
    before = @wallets.map { |wallet| financial_state(wallet) }

    results = @item.process_accounts

    assert_equal before, @wallets.map { |wallet| financial_state(wallet) }, "holding refusal committed positions, balance, anchor, activity or Cash"
    assert_equal [ @portfolio.id ], results.pluck(:trade_republic_account_id)
    assert_equal false, results.sole[:success]
    assert_match(/Holding ownership collision/, results.sole[:error])
    assert_nil collision.reload.account_provider_id
    assert_not cash_wallet.entries.exists?(external_id: "trade_republic_event_atomic-cash")

    collision.update!(date: Date.yesterday)
    preserved = collision.reload.attributes
    assert_mixed_success(cash, cash_wallet)
    assert_equal preserved, collision.reload.attributes
  end

  test "a late Cash write refusal also rolls back the mixed Portfolio publication" do
    cash, cash_wallet = prepare_mixed_refresh
    cash_wallet.entries.create!(date: Date.current, currency: "EUR", amount: 12, name: "Existing conflicting trade",
      source: "trade_republic", external_id: "trade_republic_event_atomic-cash",
      entryable: Trade.new(security: @a, qty: 1, currency: "EUR", price: 12))
    before = @wallets.map { |wallet| financial_state(wallet) }

    results = @item.process_accounts

    assert_equal before, @wallets.map { |wallet| financial_state(wallet) }, "late Cash failure left an independently committed Portfolio publication"
    assert_equal [ @portfolio.id ], results.pluck(:trade_republic_account_id)
    assert_equal false, results.sole[:success]
    assert_match(/different entryable type/, results.sole[:error])
  end

  test "the second mixed wallet refusal rolls back the first wallet and prevents Cash publication" do
    cash, cash_wallet = prepare_mixed_refresh
    coin = security("XF000BTC0017")
    crypto = @item.trade_republic_accounts.create!(name: "Crypto", kind: :crypto, currency: "EUR")
    crypto_wallet = link(crypto, Depository.new)
    collision = holding(crypto_wallet, coin, price: 7, owner: nil)
    cache([ position(@a, 21), position(@b, 34), position(coin, 35) ])
    before = @wallets.map { |wallet| financial_state(wallet) }

    results = @item.process_accounts

    assert_equal before, @wallets.map { |wallet| financial_state(wallet) }
    assert_equal [ @portfolio.id, crypto.id ], results.pluck(:trade_republic_account_id)
    assert_equal [ false, false ], results.pluck(:success)
    assert results.all? { |result| result[:error].include?("Holding ownership collision") }, results.inspect

    collision.update!(date: Date.yesterday)
    preserved = collision.reload.attributes
    results = @item.process_accounts
    assert_equal [ @portfolio.id, crypto.id, cash.id ], results.pluck(:trade_republic_account_id)
    assert_equal [ true, true, true ], results.pluck(:success), results.inspect
    assert_equal [ 110, 70, 500 ], [ @wallet, crypto_wallet, cash_wallet ].map { |wallet| wallet.reload.balance }
    assert_equal preserved, collision.reload.attributes
  end

  %i[portfolio crypto].each do |mixed_kind|
    test "#{mixed_kind} mixed with a dedicated sibling refuses the split without advancing Cash" do
      _cash, _cash_wallet = prepare_mixed_refresh
      crypto = @item.trade_republic_accounts.create!(name: "Crypto", kind: :crypto, currency: "EUR")
      crypto_wallet = link(crypto, Crypto.new(subtype: "exchange"))
      @wallet.update!(plaid_account_id: nil) if mixed_kind == :crypto
      crypto_wallet.update!(plaid_account_id: plaid_accounts(:one).id) if mixed_kind == :crypto
      before = @wallets.map { |wallet| financial_state(wallet) }
      results = @item.process_accounts
      assert_equal [ @portfolio.id, crypto.id ], results.pluck(:trade_republic_account_id)
      assert_equal [ false, false ], results.pluck(:success)
      assert results.all? { |result| result[:error].include?("requires dedicated linked accounts") }, results.inspect
      assert_equal before, @wallets.map { |wallet| financial_state(wallet) }
    end
  end

  private
    def other_connection(&operation)
      writer = AccountProvider.lease_connection.select_value("SELECT pg_backend_pid()")
      @route_worker = Thread.new do
        AccountProvider.connection_pool.with_connection do |connection|
          pid = connection.select_value("SELECT pg_backend_pid()")
          AccountProvider.transaction do
            connection.execute("SET LOCAL lock_timeout = '5s'")
            operation.call
          end
          pid
        end
      end
      assert @route_worker.join(6), "route change did not commit while preflight was paused"
      assert_not_equal writer, @route_worker.value
    end

    def native_wallet(accountable)
      @family.accounts.create!(name: "Atomic test wallet", currency: "EUR", balance: 9, cash_balance: 0, accountable: accountable)
        .tap { |wallet| @wallets << wallet }
    end

    def link(provider, accountable)
      native_wallet(accountable).tap { |wallet| assert provider.ensure_account_provider!(wallet) }
    end

    def security(ticker, mapped: false)
      Security.create!(ticker: ticker, name: ticker, offline: !mapped, exchange_operating_mic: ("XETR" if mapped),
        price_provider: ("yahoo_finance" if mapped), logo_url: "https://example.test/atomic.svg").tap { |security| @securities << security }
    end

    def cache(rows)
      @portfolio.reload.update!(holdings_snapshot_complete: true, last_positions_sync: 2.hours.ago, raw_positions_payload: rows)
    end

    def position(security, price, **listing)
      { isin: security.ticker, quantity: "2", price: price.to_s, price_currency: "EUR", price_source: "ticker",
        price_observed_at: 2.hours.ago.iso8601 }.merge(listing)
    end

    def market_for(security, &pause)
      Setting.stubs(:enabled_securities_providers).returns([ "yahoo_finance" ])
      market = mock("cold fixture market")
      Provider::Registry.any_instance.stubs(:get_provider).with(:yahoo_finance).returns(market)
      market.expects(:fetch_security_prices).with do |**kwargs|
        assert_equal 0, Account.connection.open_transactions
        pause.call
        kwargs[:symbol] == security.ticker && kwargs[:exchange_operating_mic] == "XETR" && kwargs[:end_date] == Date.current
      end.returns(provider_success_response([ Provider::SecurityConcept::Price.new(symbol: security.ticker,
        exchange_operating_mic: "XETR", date: Date.current, currency: "EUR", price: 35) ]))
    end

    def holding(wallet, security, price:, owner: @link)
      wallet.holdings.create!(date: Date.current, currency: "EUR", qty: 1, price: price, amount: price,
        security: security, account_provider: owner, cost_basis: 3, cost_basis_source: "manual", cost_basis_locked: true)
    end

    def prepare_mixed_refresh
      @wallet.update!(plaid_account_id: plaid_accounts(:one).id)
      holding(@wallet, @a, price: 9)
      cache([ position(@a, 21), position(@b, 34) ])
      cash = @item.trade_republic_accounts.create!(name: "Cash", kind: :cash, currency: "EUR", current_balance: 500, cash_balance: 500,
        raw_timeline_payload: [ { id: "atomic-cash", timestamp: 1.hour.ago.iso8601, category: "PAYMENT_RECEIVED",
          eventType: "PAYMENT_INBOUND", detail: { amount: "12", currency: "EUR" } } ])
      [ cash, link(cash, Depository.new) ]
    end

    def assert_mixed_success(cash, cash_wallet)
      results = @item.process_accounts
      assert_equal [ @portfolio.id, cash.id ], results.pluck(:trade_republic_account_id)
      assert_equal [ true, true ], results.pluck(:success), results.inspect
      assert_equal 110, @wallet.reload.balance
      assert_equal [ [ @a.id, @link.id, 42 ], [ @b.id, @link.id, 68 ] ].sort,
        @wallet.holdings.where(date: Date.current).pluck(:security_id, :account_provider_id, :amount).sort
      assert_equal [ 500, 500 ], cash_wallet.reload.attributes.values_at("balance", "cash_balance")
      assert_equal(-12, cash_wallet.entries.find_by!(external_id: "trade_republic_event_atomic-cash").amount)
    end

    def financial_state(wallet)
      [ wallet.reload.attributes, wallet.holdings.order(:id).map(&:attributes), wallet.balances.order(:id).map(&:attributes),
        wallet.entries.order(:id).map { |entry| [ entry.attributes, entry.entryable.attributes ] } ]
    end
end
