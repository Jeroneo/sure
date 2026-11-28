require "test_helper"
require_relative "../support/coinbase_roster_fixture"

class CoinbaseClosedHistoryTest < ActiveSupport::TestCase
  test "an exact provider UTC candle replaces a formerly accepted intraday row in place" do
    Time.use_zone("America/Los_Angeles") do
      travel_to(Time.utc(2026, 11, 27, 1)) do
        prepare_wallet(stamp: "2026-11-26T00:30:00Z")
        assert_equal day(26), Date.current
        stale = quote(26, 125)
        observer = ->(*args) do
          sql = args.last.fetch(:sql)
          @locked = true if sql.match?(/FROM "(?:coinbase_items|coinbase_accounts|accounts|holdings|security_prices)".*FOR (?:UPDATE|SHARE|NO KEY UPDATE)/m)
        end
        request = binance_closes(26, [ 110 ]) do
          refute @locked, "Binance must precede publication locks"
        end

        ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
          CoinbaseAccount::PortfolioHistoryMaterializer.new(@account.reload, @source.reload).materialize
        end
        assert @locked
        assert_requested request, times: 1
        assert_equal [ 110, false ], stale.reload.attributes.values_at("price", "provisional")
        assert_equal [ [ day(26), 220 ], [ day(27), 250 ] ], closes

        stale.update_columns(updated_at: day(25).to_time(:utc))
        before = stale.reload.attributes
        @locked = false
        CoinbaseAccount::PortfolioHistoryMaterializer.new(@account.reload, @source.reload).materialize
        assert_equal before, stale.reload.attributes
        assert_requested request, times: 2
      end
    end
  end

  test "unavailable provider cannot certify a populated nonprovisional cache or replace previous balances" do
    on_test_day do
      prepare_wallet
      quote(25, 90)
      quote(26, 125)
      @account.balances.create!(date: day(26), currency: "EUR", balance: 175, start_non_cash_balance: 175)
      Security.any_instance.stubs(:price_data_provider).returns(nil)
      before = financial_rows
      child = run_child
      assert_predicate child, :failed?
      assert_match(/closed quote unavailable/, child.error)
      assert_equal before, financial_rows
    end
  end

  test "ordinary child in a non UTC zone separates the current poll from the last closed day" do
    Time.use_zone("America/Los_Angeles") do
      travel_to(Time.utc(2026, 11, 27, 1)) do
        assert_equal day(26), Date.current
        prepare_wallet(stamp: "2026-11-25T00:30:00Z")
        quote(25, 90)
        quote(26, 110)
        binance_closes(25, [ 90, 110 ])
        mark = @account.holdings.where(account_provider: @link).sole
        child = run_child

        assert_predicate child, :completed?, child.error
        assert_equal day(25), @account.entries.trades.sole.date
        assert_equal [ [ day(25), 180 ], [ day(26), 220 ], [ day(27), 250 ] ], closes
        assert_equal day(27), mark.reload.date, "the poll must not use the Rails-local date as the UTC close"
        assert_equal "coinbase_#{@source.account_id}_#{day(27)}", mark.external_id
        assert_equal [ 250, 0 ], @account.reload.attributes.values_at("balance", "cash_balance")
      end
    end
  end

  test "closed bitcoin basis uses accepted fee inclusive settlement and not quote or poll" do
    on_test_day do
      prepare_wallet
      quote(25, 90)
      quote(26, 110)
      binance_closes(25, [ 90, 110 ])
      child = run_child
      assert_predicate child, :completed?, child.error
      assert_equal [ [ day(25), 2, 90, 180, 72 ], [ day(26), 2, 110, 220, 72 ] ],
        @account.holdings.where(account_provider_id: nil).order(:date).pluck(:date, :qty, :price, :amount, :cost_basis)
      assert_equal 1, @account.entries.count
    end
  end

  test "a closed foreign reward dilutes known economic principal without acquiring FX from its receipt mark" do
    on_test_day do
      prepare_wallet(reward: true)
      ExchangeRate.expects(:provider).never
      binance_closes(25, [ 90, 110 ])
      child = run_child
      assert_predicate child, :completed?, child.error
      assert_equal [ [ day(25), 2, 72 ], [ day(26), 3, 48 ] ],
        @account.holdings.where(account_provider_id: nil).order(:date).pluck(:date, :qty, :cost_basis)
    end
  end

  test "an old reverse balance before source ownership does not shadow its retained provider observation" do
    on_test_day do
      prepare_wallet
      quote(25, 90)
      quote(26, 110)
      binance_closes(25, [ 90, 110 ])
      observation = @account.holdings.create!(account_provider: @link, security: @security, date: day(24),
        currency: "EUR", qty: 3, price: 107, amount: 321, external_id: "old-provider-observation")
      facts = observation.attributes
      @account.balances.create!(date: day(24), currency: "EUR", balance: 321, start_non_cash_balance: 321)

      child = run_child
      assert_predicate child, :completed?, child.error
      assert_equal [ [ day(25), 180 ], [ day(26), 220 ], [ day(27), 250 ] ], closes
      assert_equal facts, observation.reload.attributes
    end
  end

  [ :missing, :future_only, :zero, :provisional ].each do |scenario|
    test "#{scenario} quote cannot publish any closed history" do
      on_test_day do
        prepare_wallet
        quote(25, 90)
        case scenario
        when :future_only then quote(27, 120)
        when :zero then quote(26, 0)
        when :provisional then quote(26, 110, provisional: true)
        end
        binance_closes(25, [ 90, nil ])
        before = financial_rows
        child = run_child
        assert_predicate child, :failed?
        assert_match(/closed quote unavailable.*#{day(26)}/, child.error)
        assert_equal before, financial_rows
      end
    end
  end

  test "price preflight uses the configured provider without locks and cannot carry a returned close into a missing day" do
    on_test_day do
      prepare_wallet
      @security.update!(offline: false)
      provider = Provider::BinancePublic.new
      Security.any_instance.stubs(:price_data_provider).returns(provider)
      transaction_depth = Account.connection.open_transactions
      provider.expects(:fetch_security_prices).with do |params|
        assert_equal transaction_depth, Account.connection.open_transactions, "no publication transaction during price fetch"
        params[:start_date] == day(25) && params[:end_date] == day(26)
      end.returns(quoted_closes(25 => 90))
      before = financial_rows
      child = run_child
      assert_predicate child, :failed?
      assert_match(/closed quote unavailable.*#{day(26)}/, child.error)
      assert_equal before, financial_rows
      assert_empty @security.prices, "a failed quote batch should not publish a partial cache"
    end
  end

  test "manual trade and mixed provider ownership refuse without touching financial rows" do
    on_test_day do
      prepare_wallet
      quote(25, 90)
      quote(26, 110)
      trade = @account.entries.create!(date: day(25), name: "Manual purchase", currency: "EUR", amount: 100,
        entryable: Trade.new(qty: 1, price: 100, currency: "EUR", security: @security))
      before = financial_rows
      child = run_child
      assert_predicate child, :failed?
      assert_match(/mixed\/manual/, child.error)
      assert_equal before, financial_rows

      trade.destroy!
      @account.update_columns(plaid_account_id: plaid_accounts(:one).id)
      before = financial_rows
      child = run_child
      assert_predicate child, :failed?
      assert_match(/dedicated, unchanged account route/, child.error)
      assert_equal before, financial_rows
    end
  end

  test "a direct child refuses a reroute during quote preflight" do
    on_test_day do
      prepare_wallet
      @security.update!(offline: false)
      destination = native_account("Moved Coinbase source")
      provider = Provider::BinancePublic.new
      Security.any_instance.stubs(:price_data_provider).returns(provider)
      provider.expects(:fetch_security_prices).with do |_params|
        @link.update!(account: destination)
        true
      end.returns(quoted_closes(25 => 90, 26 => 110))
      before = financial_rows
      child = run_child
      assert_predicate child, :failed?
      assert_match(/ownership changed/, child.error)
      assert_equal destination.id, @link.reload.account_id
      assert_equal before, financial_rows
      assert_empty destination.balances
      assert_empty destination.holdings
    end
  end

  test "a first Coinbase link during generic preflight fences a direct child before holding or balance writes" do
    on_test_day do
      candidate = native_account("First Coinbase link")
      item = candidate.family.coinbase_items.create!(name: "Coinbase test", api_key: "fixture", api_secret: "fixture")
      source = item.coinbase_accounts.create!(name: "BTC", account_id: "new-first-link", currency: "BTC")
      importer = stub("account market preflight")
      Account::MarketDataImporter.expects(:new).with(candidate).returns(importer)
      importer.expects(:import_all).with do
        AccountProvider.create!(account: candidate, provider: source)
        true
      end
      child = run_child(candidate)
      assert_predicate child, :failed?
      assert_match(/Coinbase ownership changed before generic balance publication/, child.error)
      assert_equal candidate.id, source.reload.account_provider.account_id
      assert_empty candidate.balances
      assert_empty candidate.holdings
    end
  end

  test "locked recheck refuses a changed close without partial holding or balance writes" do
    on_test_day do
      prepare_wallet
      quote(25, 90)
      changed = quote(26, 110)
      binance_closes(25, [ 90, 110 ])
      lock_routes = CoinbaseAccount.method(:lock_publication_routes!)
      wallets = @item.coinbase_accounts.index_by(&:id)
      changed_during_wait = false
      CoinbaseAccount.expects(:lock_publication_routes!).with do |item, routes|
        lock_routes.call(item, routes)
        changed_during_wait = true
        changed.update_columns(price: 99)
        true
      end.returns([ wallets, { @account.id => @account.reload } ])
      before = financial_rows
      child = run_child
      assert changed_during_wait
      assert_predicate child, :failed?
      assert_match(/closed quotes changed/, child.error)
      assert_equal before, financial_rows
      assert_equal 110, changed.reload.price
    end
  end

  test "a direct child refuses source evidence changed during quote preflight" do
    on_test_day do
      prepare_wallet
      @security.update!(offline: false)
      provider = Provider::BinancePublic.new
      Security.any_instance.stubs(:price_data_provider).returns(provider)
      provider.expects(:fetch_security_prices).with do |_params|
        payload = @source.reload.raw_transactions_payload.merge("fetched_at" => 1.minute.ago.iso8601)
        @source.update!(raw_transactions_payload: payload)
        true
      end.returns(quoted_closes(25 => 90, 26 => 110))
      before = financial_rows
      child = run_child
      assert_predicate child, :failed?
      assert_match(/inputs changed during price preflight/, child.error)
      assert_equal before, financial_rows
    end
  end

  [ [ "reconciliation", 24 ], [ "reconciliation", 25 ], [ "reconciliation", 27 ], [ "opening_anchor", 24 ] ].each do |kind, date|
    test "conflicting #{kind} on day #{date} refuses closed history without replacing manual balances" do
      on_test_day do
        prepare_wallet
        binance_closes(25, [ 90, 110 ])
        entry = @account.entries.create!(date: day(date), name: "Retained manual boundary", amount: 777, currency: "EUR",
          entryable: Valuation.new(kind: kind))
        @account.balances.create!(date: day(date), currency: "EUR", balance: 777, start_non_cash_balance: 777)
        before = financial_rows

        error = assert_raises(CoinbaseAccount::PortfolioHistoryMaterializer::Unavailable) do
          CoinbaseAccount::PortfolioHistoryMaterializer.new(@account.reload, @source.reload).materialize
        end
        assert_match(/manual valuation conflicts/, error.message)
        assert_equal before, financial_rows
        assert_equal 777, entry.reload.amount
      end
    end
  end

  test "a source-consistent reconciliation remains intact without replacing the accepted daily market projection" do
    on_test_day do
      prepare_wallet
      binance_closes(25, [ 90, 110 ])
      entry = @account.entries.create!(date: day(25), name: "Matching manual boundary", amount: 180, currency: "EUR",
        entryable: Valuation.new(kind: "reconciliation"))
      before = [ entry.attributes, entry.entryable.attributes ]

      CoinbaseAccount::PortfolioHistoryMaterializer.new(@account.reload, @source.reload).materialize

      assert_equal [ [ day(25), 180 ], [ day(26), 220 ], [ day(27), 250 ] ], closes
      assert_equal before, [ entry.reload.attributes, entry.entryable.reload.attributes ]
    end
  end

  test "a manual boundary added during quote preflight is rechecked before any publication" do
    on_test_day do
      prepare_wallet
      before = [ @account.holdings, @account.balances ].map { |rows| rows.reorder(:id).map(&:attributes) }
      entry = nil
      binance_closes(25, [ 90, 110 ]) do
        entry = @account.entries.create!(date: day(25), name: "Concurrent manual boundary", amount: 777, currency: "EUR",
          entryable: Valuation.new(kind: "reconciliation"))
      end

      assert_raises(CoinbaseAccount::PortfolioHistoryMaterializer::Unavailable) do
        CoinbaseAccount::PortfolioHistoryMaterializer.new(@account.reload, @source.reload).materialize
      end
      assert_equal before, [ @account.holdings, @account.balances ].map { |rows| rows.reorder(:id).map(&:attributes) }
      assert_equal 777, entry.reload.amount
      assert_empty @security.prices
    end
  end

  test "equal numeric amounts in a foreign manual valuation do not prove a matching account value" do
    on_test_day do
      prepare_wallet
      binance_closes(25, [ 90, 110 ])
      @account.entries.create!(date: day(25), name: "Foreign manual boundary", amount: 180, currency: "USD",
        entryable: Valuation.new(kind: "reconciliation"))
      before = financial_rows
      assert_raises(CoinbaseAccount::PortfolioHistoryMaterializer::Unavailable) do
        CoinbaseAccount::PortfolioHistoryMaterializer.new(@account.reload, @source.reload).materialize
      end
      assert_equal before, financial_rows
    end
  end

  private
    def quoted_closes(prices)
      data = prices.map do |n, price|
        Provider::SecurityConcept::Price.new(symbol: @security.ticker, exchange_operating_mic: @security.exchange_operating_mic,
          currency: "EUR", date: day(n), price: price.to_d)
      end
      Provider::Response.new(success?: true, data: data, error: nil)
    end

    def binance_closes(first, prices, &observe)
      @security.update!(offline: false)
      provider = Provider::BinancePublic.new
      provider.stubs(:throttle_request)
      Security.any_instance.stubs(:price_data_provider).returns(provider)
      start_ms = day(first).to_time(:utc).to_i * 1000
      end_ms = day(first + prices.size).to_time(:utc).to_i * 1000 - 1
      stub_request(:get, "https://data-api.binance.vision/api/v3/klines").with(query: {
        symbol: @security.ticker, interval: "1d", startTime: start_ms, endTime: end_ms, limit: 1000
      }).to_return do
        observe&.call
        rows = prices.each_with_index.filter_map do |price, i|
          [ day(first + i).to_time(:utc).to_i * 1000, price, price, price, price ] if price
        end
        { body: rows.to_json }
      end
    end

    def day(n) = Date.new(2026, 11, n)

    def on_test_day(&block)
      Time.use_zone("UTC") { travel_to(Time.utc(2026, 11, 27, 18), &block) }
    end

    def native_account(name)
      families(:dylan_family).accounts.create!(name: name, currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
    end

    def money(amount, currency) = { "amount" => amount, "currency" => currency }

    def prepare_wallet(stamp: "2026-11-25T12:00:00Z", reward: false)
      @account = native_account("Closed Bitcoin history")
      @item = @account.family.coinbase_items.create!(name: "Coinbase test", api_key: "fixture", api_secret: "fixture")
      quantity = reward ? 3 : 2
      @source = @item.coinbase_accounts.create!(name: "BTC", account_id: "closed-fixture-btc", currency: "BTC", current_balance: quantity,
        raw_payload: { "native_balance" => money("250", "EUR") })
      @link = AccountProvider.create!(account: @account, provider: @source)
      @security = Security.create!(ticker: "BTCEUR", exchange_operating_mic: "BNCX", offline: true)
      roster = CoinbaseRosterFixture.new(@item, primary: @source)
      buy = { "id" => "fee-inclusive-buy", "type" => "buy", "status" => "completed", "created_at" => stamp,
        "source_wallet_id" => @source.account_id, "source_currency" => "BTC",
        "amount" => money("2", "BTC"), "native_amount" => money("144", "EUR"),
        "buy" => { "subtotal" => money("140", "EUR"), "total" => money("144", "EUR"), "fee" => money("4", "EUR") } }
      rows = [ buy ]
      if reward
        rows << { "id" => "foreign-reward", "type" => "staking_reward", "status" => "completed", "created_at" => "2026-11-26T12:00:00Z",
          "source_wallet_id" => @source.account_id, "source_currency" => "BTC",
          "amount" => money("1", "BTC"), "native_amount" => money("123", "USD") }
      end
      roster.cache!(@source, listing: roster.listing([ { "id" => @source.account_id, "balance" => money(quantity.to_s, "BTC") } ]), rows: rows)
      CoinbaseAccount::Processor.new(@source.reload).process
    end

    def quote(n, price, provisional: false)
      @security.prices.create!(date: day(n), currency: "EUR", price: price, provisional: provisional)
    end

    def run_child(account = @account)
      child = account.reload.sync_later
      SyncJob.perform_now(child)
      child.reload
    end

    def closes
      @account.balances.order(:date).pluck(:date, :end_non_cash_balance)
    end

    def financial_rows
      [ @account.holdings, @account.balances, @account.entries, @account.trades ].map { |relation| relation.reorder(:id).map(&:attributes) }
    end
end
