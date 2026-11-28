require "test_helper"

class TradeRepublicValuationRegressionTest < ActiveSupport::TestCase
  include ProviderTestHelper

  setup do
    travel_to Time.utc(2026, 11, 27, 19)
    @portfolio = trade_republic_accounts(:main_account)
    @item = @portfolio.trade_republic_item
    @wallet = wallet("Regression Portfolio", Investment.new)
    @portfolio.ensure_account_provider!(@wallet)
    Setting.stubs(:enabled_securities_providers).returns([])
    ExchangeRate.stubs(:provider).returns(nil)
  end

  test "mixed broker processing does not purge locked calculated BOND history or rematch old provider rows" do
    @wallet.update!(plaid_account_id: plaid_accounts(:one).id)
    shared = Security.create!(ticker: "BOND", name: "Shared placeholder", exchange_operating_mic: "XHAM", offline: true)
    old = holding(shared, date: Date.current - 2, account_provider: nil,
      cost_basis: 4, cost_basis_locked: true, cost_basis_source: "manual")
    isin = "FR0014009O62"
    holding(shared, date: Date.yesterday, external_id: "trade_republic_position_DE1234_#{isin}_#{Date.yesterday}")
    @wallet.balances.create!(date: Date.yesterday, currency: "EUR", balance: 42, cash_balance: 0)
    @wallet.entries.create!(date: Date.yesterday, currency: "EUR", amount: 42, name: "Old bond", source: "trade_republic",
      entryable: Trade.new(security: shared, qty: 2, currency: "EUR", price: 21))
    before = history
    cache([ position(isin, price: 12, symbol: "BOND", exchange_slug: "LSX").merge("quantity" => "3") ])

    TradeRepublicAccount::Processor.new(@portfolio).process

    assert Holding.exists?(old.id), "A provenance-free purge erased the historical manually locked BOND row"
    assert_equal before, history
    today = @wallet.holdings.find_by!(date: Date.current)
    assert_equal [ isin, 3, 36 ], [ today.security.ticker, today.qty, today.amount ]
  end

  test "a provider A observation reprices the locked effective B in place and carries both identities to tomorrow" do
    a = offline("TR-REG-A")
    b = offline("TR-REG-B")
    cache([ position(a.ticker, price: 20) ])
    process
    original = @wallet.current_holdings.sole
    original.set_manual_cost_basis!(13)
    original.remap_security!(b)
    original.reload
    identity = original.slice(:security_id, :account_provider_id, :provider_security_id, :security_locked,
      :cost_basis, :cost_basis_locked, :cost_basis_source, :external_id)
    b.prices.create!(date: Date.current, currency: "EUR", price: 61)
    manual = holding(offline("TR-REG-MANUAL"), date: Date.current, account_provider: nil)
    manual_before = manual.attributes

    local_sync

    same_day = @wallet.holdings.find_by!(date: Date.current, account_provider: @portfolio.account_provider, qty: 2)
    assert_equal b.id, same_day.security_id
    assert_equal original.id, same_day.id
    assert_equal identity, same_day.slice(*identity.keys)
    assert_equal a.id, same_day.provider_security_id
    assert_equal 122, @wallet.reload.balance
    assert_equal manual_before, manual.reload.attributes
    assert_not @wallet.holdings.exists?(security: a)

    travel 1.day
    local_sync
    tomorrow = @wallet.holdings.find_by!(date: Date.current, account_provider: @portfolio.account_provider, qty: 2)
    assert_equal identity.except("external_id"), tomorrow.slice(*identity.keys).except("external_id")
    assert_equal 122, tomorrow.amount
    assert_equal same_day.attributes, original.reload.attributes
    assert_equal manual_before, manual.reload.attributes
  end

  test "local publication refuses a same-key unowned holding instead of claiming or overwriting it" do
    a = offline("TR-REG-CONFLICT")
    holding(a, date: Date.current, account_provider: nil, cost_basis: 17, cost_basis_locked: true, cost_basis_source: "manual")
    cache([ position(a.ticker, price: 20) ])
    TradeRepublicAccount::HoldingsProcessor.new(@portfolio).process
    before = financial(@wallet)

    assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { local_sync }
    assert_equal before, financial(@wallet)
  end

  test "two provider positions cannot claim one locked effective holding" do
    a = offline("TR-REG-OWNER-A")
    b = offline("TR-REG-OWNER-B")
    cache([ position(a.ticker, price: 20) ])
    process
    @wallet.current_holdings.sole.remap_security!(b)
    cache([ position(a.ticker, price: 40), position(b.ticker, price: 60) ], at: 30.minutes.ago)
    TradeRepublicAccount::HoldingsProcessor.new(@portfolio).process
    before = financial(@wallet)

    assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { local_sync }
    assert_equal before, financial(@wallet)
  end

  test "local sync refuses either side of a split with a mixed provider" do
    crypto_wallet = wallet("Mixed Crypto", Crypto.new(subtype: "exchange"))
    crypto = @item.trade_republic_accounts.create!(kind: "crypto", currency: "EUR", name: "Crypto")
    crypto.ensure_account_provider!(crypto_wallet)
    @wallet.update!(plaid_account_id: plaid_accounts(:one).id)
    before = [ financial(@wallet), financial(crypto_wallet) ]
    Balance::Materializer.expects(:new).never

    [ @wallet, crypto_wallet ].each do |requester|
      assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) do
        Account::Syncer.new(requester.reload).perform_sync(Sync.new)
      end
    end
    assert_equal before, [ financial(@wallet), financial(crypto_wallet) ]
  end

  test "item processing fetches the first unpriced Yahoo position before publishing" do
    equity = mapped("REGTEST.DE", "XETR", "yahoo_finance")
    cache([ position("DE0000001202", symbol: equity.ticker, exchange_slug: "XETR") ])
    assert_empty equity.prices
    market_for(equity, price: 27) { assert_empty @wallet.holdings }

    result = @item.process_accounts.sole

    assert result[:success], result[:error]
    assert_equal [ equity.id, 54 ], @wallet.current_holdings.sole.attributes.values_at("security_id", "amount")
    assert_equal "market", @portfolio.reload.position_snapshot.dig("published_positions", equity.id, "price_source")
  end

  test "local retry bootstraps a complete old cache before planning its first market fetch" do
    equity = mapped("REGLOCAL.DE", "XETR", "yahoo_finance")
    cache([ position("DE0000001201", symbol: equity.ticker, exchange_slug: "XETR") ])
    assert_empty @portfolio.position_snapshot.to_h
    market_for(equity, price: 27) { assert_empty @wallet.holdings }

    local_sync

    assert_equal [ equity.id, 54 ], @wallet.current_holdings.sole.attributes.values_at("security_id", "amount")
  end

  test "raw crypto capture uses the regional Binance EUR security and fetches its first quote" do
    coin = mapped("BTCEUR", "BNCX", "binance_public")
    cache([ position("XF000BTC0017") ])
    market_for(coin, price: 37) { assert_empty @wallet.holdings }

    process

    assert_equal [ coin.id, 74 ], @wallet.current_holdings.sole.attributes.values_at("security_id", "amount")
    assert_equal "XF000BTC0017", @portfolio.reload.position_snapshot.dig("positions", coin.id, "isin")
    assert_not Security.exists?(ticker: [ "XF000BTC0017", "CRYPTO:BTC" ])
  end

  test "first raw crypto capture respects an existing provider-owned user remap" do
    regional = mapped("SOLEUR", "BNCX", "binance_public")
    original_security = offline("XF000SOL0009")
    mapped_security = offline("TR-REG-USER-SOL")
    original = holding(original_security, date: Date.current)
    original.set_manual_cost_basis!(13)
    original.remap_security!(mapped_security)
    mapped_security.prices.create!(date: Date.current, currency: "EUR", price: 22)
    cache([ position(original_security.ticker) ])

    process

    assert_equal "2.0", @portfolio.reload.position_snapshot.dig("positions", regional.id, "qty")
    current = @wallet.current_holdings.sole
    assert_equal [ original.id, mapped_security.id, original_security.id, 44, 13, true, true ],
      current.attributes.values_at("id", "security_id", "provider_security_id", "amount", "cost_basis", "security_locked", "cost_basis_locked")
    assert_not Security.exists?(ticker: "CRYPTO:SOL")
  end

  test "an unavailable first mark retains the observation but neither wallet books activity on local retry" do
    a = offline("TR-REG-RETAINED")
    cache([ position(a.ticker, price: 29) ], at: 2.hours.ago)
    process
    coin = mapped("ETHEUR", "BNCX", "binance_public")
    crypto_wallet = wallet("Regression Crypto", Crypto.new(subtype: "exchange"))
    provider = @item.trade_republic_accounts.create!(kind: "crypto", currency: "EUR", name: "Crypto")
    provider.ensure_account_provider!(crypto_wallet)
    cash = wallet("Regression Cash", Depository.new)
    trade_republic_accounts(:cash_account).ensure_account_provider!(cash)
    cache([ position("XF000ETH0019") ])
    @portfolio.update!(raw_timeline_payload: [
      execution("rolled-back-equity", a.ticker, category: "orderExecution"),
      execution("rolled-back-crypto", "XF000ETH0019", category: "orderExecution")
    ])
    before = [ @wallet, crypto_wallet, cash ].map { |w| financial(w) }

    assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { process }
    assert_equal before, [ @wallet, crypto_wallet, cash ].map { |w| financial(w) }
    assert_equal "2.0", @portfolio.reload.position_snapshot.dig("positions", coin.id, "qty")
    assert_equal "58.0", @portfolio.position_snapshot.dig("published_positions", a.id, "amount")

    coin.prices.create!(date: Date.current, currency: "EUR", price: 17)
    captured = @portfolio.reload.position_snapshot
    assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { local_sync }
    assert_equal before, [ @wallet, crypto_wallet, cash ].map { |w| financial(w) }
    assert_equal captured, @portfolio.reload.position_snapshot

    process
    assert_equal [ 29, 51 ], [ @wallet.reload.balance, crypto_wallet.reload.balance ]
    assert_equal "trade_republic_event_rolled-back-equity", @wallet.entries.where(entryable_type: "Trade").sole.external_id
    assert_equal "trade_republic_event_rolled-back-crypto", crypto_wallet.entries.where(entryable_type: "Trade").sole.external_id
    assert_equal before.last, financial(cash)
    ledger = [ @wallet, crypto_wallet, cash ].map { |w| w.entries.order(:id).map { |e| [ e.attributes, e.entryable.attributes ] } }
    local_sync
    assert_equal ledger, [ @wallet, crypto_wallet, cash ].map { |w| w.entries.order(:id).map { |e| [ e.attributes, e.entryable.attributes ] } }
  end

  test "newer CHF broker and legacy rows without eligible FX cannot hide an older usable EUR candidate" do
    a = offline("TR-REG-FALLBACK")
    b = offline("TR-REG-NO-FALLBACK")
    holding(a, date: Date.current - 3, price: 31)
    holding(a, date: Date.yesterday, price: 91, currency: "CHF")
    ExchangeRate.where(from_currency: "CHF", to_currency: "EUR").delete_all
    ExchangeRate.create!(from_currency: "CHF", to_currency: "EUR", date: Date.tomorrow, rate: 2)
    cache([ position(a.ticker, price: 99, currency: "CHF") ])
    TradeRepublicAccount::HoldingsProcessor.new(@portfolio).process
    past = history

    local_sync
    assert_equal 62, @wallet.reload.balance
    assert_equal [ "legacy", (Date.current - 3).iso8601, "EUR" ], @portfolio.reload.position_snapshot
      .dig("published_positions", a.id).values_at("price_source", "price_date", "source_currency")
    assert_equal past, history

    cache([ position(a.ticker, price: 99, currency: "CHF"), position(b.ticker, price: 99, currency: "CHF") ], at: 30.minutes.ago)
    TradeRepublicAccount::HoldingsProcessor.new(@portfolio).process
    snapshot = @portfolio.reload.position_snapshot
    before = financial(@wallet)
    assert_raises(Money::ConversionError) { local_sync }
    assert_equal before, financial(@wallet)
    assert_equal snapshot, @portfolio.reload.position_snapshot
  end

  [ [ "COLDBUY.DE", "XETR", "yahoo_finance", "DE0000001203" ],
    [ "SOLEUR", "BNCX", "binance_public", "XF000SOL0009" ] ].each do |ticker, mic, provider, isin|
    test "item processing prices a newly delivered first buy after empty membership via #{provider}" do
      security = mapped(ticker, mic, provider)
      cache([])
      @portfolio.update!(raw_timeline_payload: [])
      assert @item.process_accounts.sole[:success]
      assert_equal({}, @portfolio.reload.position_snapshot.fetch("positions"))
      @portfolio.update!(raw_timeline_payload: [ execution("cold-buy", isin, category: "orderExecution").tap do |event|
        event.fetch("detail").merge!("symbol" => ticker, "exchange_slug" => mic)
      end ])
      assert_empty @wallet.trades
      assert_empty @wallet.holdings
      assert_empty security.prices
      market_for(security, price: 27) do
        assert_empty @wallet.trades
        assert_empty @wallet.holdings
        assert_equal({}, @portfolio.reload.position_snapshot.fetch("published_positions"))
      end

      result = @item.process_accounts.sole
      assert result[:success], result[:error]
      assert_equal [ security.id, 1, 19 ], @wallet.trades.sole.attributes.values_at("security_id", "qty", "price")
      assert_equal [ security.id, 1, 27 ], @wallet.current_holdings.sole.attributes.values_at("security_id", "qty", "amount")
      assert_equal 27, @wallet.reload.balance
    end
  end

  [ :broker, :legacy ].each do |source|
    test "local sync imports prior-only CHF FX for a cold #{source} fallback" do
      security = offline("TR-FX-#{source}")
      date = Date.yesterday
      @wallet.family.update!(currency: "EUR")
      @portfolio.update!(raw_timeline_payload: [])
      cache([ position(security.ticker, price: 20, currency: "CHF").merge("price_observed_at" => date.to_time.iso8601) ]) if source == :broker
      holding(security, date: date, price: 20, currency: "CHF") if source == :legacy
      # The legacy mark need not have the denomination of the wallet; the
      # complete membership still supplies the quantity in this case.
      cache([ position(security.ticker) ]) if source == :legacy
      ExchangeRate.where(from_currency: "CHF", to_currency: "EUR").delete_all
      assert_empty security.prices
      assert_empty @wallet.entries
      before = financial(@wallet)
      # A newer cached rate is not eligible for the actual older mark.
      ExchangeRate.create!(from_currency: "CHF", to_currency: "EUR", date: date + 1, rate: 2)
      fx_for(date, rate_date: nil)
      error = source == :broker ? Money::ConversionError : Provider::TradeRepublicClient::ProviderUnavailable
      assert_raises(error) { local_sync }
      assert_equal before, financial(@wallet)
      assert_empty ExchangeRate.where(from_currency: "CHF", to_currency: "EUR", date: ..date)

      # Use a fresh cold cache so the ordinary importer fetches again.
      ExchangeRate.where(from_currency: "CHF", to_currency: "EUR").delete_all
      fx_for(date, rate_date: date - 1)
      local_sync
      assert_equal 32, @wallet.reload.balance
      assert_equal [ source == :broker ? "ticker" : "legacy", "CHF", date.iso8601 ],
        @portfolio.reload.position_snapshot.dig("published_positions", security.id).values_at("price_source", "source_currency", "price_date")
      assert_equal before[1].select { |row| row["date"] < Date.current }, history.first
    end
  end

  %i[local_sync repair setup].each do |path|
    test "#{path} preserves the ledger when a rolled-back buy gains a market price" do
      security = mapped("RETRYBUY.DE", "XETR", "yahoo_finance")
      cache([])
      @portfolio.update!(raw_timeline_payload: [])
      process
      travel 1.day
      event = execution("retry-buy", "DE0000001203", category: "orderExecution")
      event.fetch("detail").merge!("symbol" => security.ticker, "exchange_slug" => security.exchange_operating_mic)
      @portfolio.reload.update!(raw_timeline_payload: [ event ])
      before = financial(@wallet)
      before_snapshot = @portfolio.reload.position_snapshot
      assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { process }
      assert_equal before, financial(@wallet)
      assert_empty security.prices

      assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { retry_first_buy(path) }
      assert_equal before, financial(@wallet)
      assert_equal before_snapshot, @portfolio.reload.position_snapshot
      security.prices.create!(date: Date.current, currency: "EUR", price: 27)

      assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { retry_first_buy(path) }
      assert_equal before, financial(@wallet)
      assert_equal before_snapshot, @portfolio.reload.position_snapshot

      # Actual broker activity processing, not repricing, may book the buy.
      result = @item.process_accounts.sole
      assert result[:success], result[:error]
      entry = @wallet.entries.sole
      assert_equal [ "trade_republic_event_retry-buy", security.id, 1, 19 ],
        [ entry.external_id, *entry.trade.attributes.values_at("security_id", "qty", "price") ]
      assert_equal [ security.id, 1, 27 ], @wallet.current_holdings.sole.attributes.values_at("security_id", "qty", "amount")
      assert_equal 27, @wallet.reload.balance
      assert_equal before[2], @wallet.balances.where(date: ...Date.current).order(:id).map(&:attributes)
      ledger = [ @wallet.entries, @wallet.trades ].map { |rows| rows.reload.map(&:attributes) }
      retry_first_buy(path)
      assert_equal ledger, [ @wallet.entries, @wallet.trades ].map { |rows| rows.reload.map(&:attributes) }
      assert_equal 1, @wallet.current_holdings.sole.qty
    end
  end

  test "local sync discovers an older foreign mark when the newer mark has no FX" do
    security = offline("TR-OLDER-FX")
    @wallet.family.update!(currency: "EUR")
    @portfolio.update!(raw_timeline_payload: [])
    cache([ position(security.ticker) ])
    older = Date.current - 10
    newer = Date.yesterday
    holding(security, date: older, price: 20, currency: "CHF")
    holding(security, date: newer, price: 25, currency: "CHF")
    ExchangeRate.where(from_currency: "CHF", to_currency: "EUR").delete_all
    fx = mock("cold CHF/EUR exchange rate provider")
    ExchangeRate.stubs(:provider).returns(fx)
    depth = Account.connection.open_transactions
    [ older, newer ].each do |date|
      fx.expects(:fetch_exchange_rates).with do |**kwargs|
        assert_equal depth, Account.connection.open_transactions
        kwargs[:from] == "CHF" && kwargs[:to] == "EUR" && kwargs[:end_date] == date
      end.returns(provider_success_response(date == newer ? [] : [ Provider::ExchangeRateConcept::Rate.new(
        date: older - 1, from: "CHF", to: "EUR", rate: BigDecimal("0.8")) ]))
    end
    prior_holdings = history.first

    local_sync

    assert_equal 32, @wallet.reload.balance
    assert_equal [ "legacy", older.iso8601, "CHF" ], @portfolio.reload.position_snapshot
      .dig("published_positions", security.id).values_at("price_source", "price_date", "source_currency")
    assert_equal prior_holdings, history.first
  end

  test "new Crypto routing refuses to close a Portfolio SOL holding with locked mapping and manual basis" do
    coin = mapped("SOLEUR", "BNCX", "binance_public")
    custom = offline("TR-LOCKED-SOL")
    cache([ position("XF000SOL0009", price: 20) ])
    process
    original = @wallet.current_holdings.sole
    original.set_manual_cost_basis!(13)
    original.remap_security!(custom)
    travel 1.day
    crypto = link_crypto
    before = [ financial(@wallet), financial(crypto), @portfolio.reload.position_snapshot ]

    error = assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { local_sync }
    assert_match(/locked Trade Republic holding/, error.message)
    assert_equal before, [ financial(@wallet), financial(crypto), @portfolio.reload.position_snapshot ]
    assert_equal [ coin.id, custom.id, 13, 2 ], original.reload.attributes.values_at("provider_security_id", "security_id", "cost_basis", "qty")
  end

  test "conflicting copies of a post-observation trade refuse both sync paths without changing either wallet" do
    coin = mapped("SOLEUR", "BNCX", "binance_public")
    cache([])
    @portfolio.update!(raw_timeline_payload: [])
    process
    crypto = link_crypto
    event = execution("dup", "XF000SOL0009", category: "orderExecution")
    @portfolio.update!(raw_timeline_payload: [ event ])
    create_trade_copy(@wallet, coin, qty: 1)
    copy = create_trade_copy(crypto, coin, qty: 2)
    coin.prices.create!(date: Date.current, currency: "EUR", price: 25)
    before = [ financial(@wallet), financial(crypto) ]

    [ -> { local_sync }, -> { process } ].each do |sync|
      error = assert_raises(Provider::TradeRepublicClient::MalformedResponse, &sync)
      assert_match(/Conflicting Trade Republic trade copies/, error.message)
      assert_equal before, [ financial(@wallet), financial(crypto) ]
    end

    copy.entryable.update!(qty: 1)
    local_sync
    assert_equal [ 0, 25, 1 ], [ @wallet.reload.balance, crypto.reload.balance, crypto.current_holdings.sole.qty ]
  end

  test "both current readers expose publication membership and preserve unrelated manual rows including after close" do
    security = offline("TR-READER-OWNED")
    manual = holding(offline("TR-READER-MANUAL"), date: Date.current, account_provider: nil)
    before = manual.attributes
    cache([ position(security.ticker, price: 20) ])
    process
    published = @portfolio.reload.position_snapshot.dig("published_positions", security.id, "holding_id")
    assert_published_holdings([ published ], 40)

    cache([], at: 15.minutes.ago)
    process
    local_sync
    assert_published_holdings([], 0)
    assert_equal before, manual.reload.attributes
  end

  private

    def retry_first_buy(path)
      case path
      when :repair
        TradeRepublicRepairJob.perform_now(@item)
        Account::Syncer.new(@wallet.reload).perform_sync(@wallet.syncs.last!)
      when :setup
        TradeRepublicAccount::BalanceMaterializer.new(@wallet.reload).materialize_balances
      else
        local_sync
      end
    end

    def assert_published_holdings(ids, balance)
      current = @wallet.reload.current_holdings
      grouped = Holding::CurrentForInvestmentAccounts.new([ @wallet.id ]).relation
      [ current, grouped ].each do |reader|
        assert_equal ids, reader.pluck(:id)
        assert_equal balance, reader.sum(:amount)
      end
      assert_equal balance, @wallet.balance
    end

    def link_crypto
      crypto = @item.trade_republic_accounts.create!(kind: "crypto", currency: "EUR", name: "Crypto")
      crypto_wallet = wallet("Regression Crypto", Crypto.new(subtype: "exchange"))
      crypto.ensure_account_provider!(crypto_wallet)
      crypto_wallet
    end

    def create_trade_copy(wallet, security, qty:)
      wallet.entries.create!(date: Date.current, currency: "EUR", amount: 19, name: "SOL", source: "trade_republic",
        external_id: "trade_republic_event_dup", entryable: Trade.new(security: security, qty: qty, currency: "EUR", price: 19,
          extra: { trade_republic: { event_id: "dup", isin: "XF000SOL0009" } }))
    end

    def fx_for(mark_date, rate_date:)
      fx = mock("CHF/EUR exchange rate provider")
      ExchangeRate.stubs(:provider).returns(fx)
      depth = Account.connection.open_transactions
      fx.expects(:fetch_exchange_rates).with do |**kwargs|
        assert_equal depth, Account.connection.open_transactions, "FX fetch opened a financial transaction"
        kwargs[:from] == "CHF" && kwargs[:to] == "EUR" && kwargs[:start_date] <= mark_date - 1 && kwargs[:end_date] >= mark_date
      end.returns(provider_success_response(rate_date ? [ Provider::ExchangeRateConcept::Rate.new(
        date: rate_date, from: "CHF", to: "EUR", rate: BigDecimal("0.8")) ] : []))
    end

    def wallet(name, accountable)
      @item.family.accounts.create!(name: name, currency: "EUR", balance: 10, cash_balance: 0, accountable: accountable)
    end

    def offline(ticker)
      Security.create!(ticker: ticker, name: ticker, offline: true)
    end

    def mapped(ticker, mic, provider)
      Security.create!(ticker: ticker, name: ticker, logo_url: "https://example.test/fixture.svg",
        exchange_operating_mic: mic, price_provider: provider)
    end

    def market_for(security, price:, &before_fetch)
      Setting.stubs(:enabled_securities_providers).returns([ security.price_provider ])
      provider = mock(security.price_provider)
      Provider::Registry.any_instance.stubs(:get_provider).with(security.price_provider.to_sym).returns(provider)
      transaction_depth = Account.connection.open_transactions
      provider.expects(:fetch_security_prices).with do |**kwargs|
        assert_equal transaction_depth, Account.connection.open_transactions, "market fetch opened a financial transaction"
        before_fetch.call
        kwargs[:symbol] == security.ticker && kwargs[:exchange_operating_mic] == security.exchange_operating_mic && kwargs[:end_date] == Date.current
      end.returns(provider_success_response([ Provider::SecurityConcept::Price.new(symbol: security.ticker,
        exchange_operating_mic: security.exchange_operating_mic, date: Date.current, currency: "EUR", price: price) ]))
    end

    def execution(id, isin, category:)
      { id: id, timestamp: 30.minutes.ago.iso8601, category: category, eventType: "TRADING_TRADE_EXECUTED",
        detail: { isin: isin, quantity: "1", price: "19", amount: "19", currency: "EUR" } }.deep_stringify_keys
    end

    def position(isin, price: nil, currency: "EUR", **listing)
      { isin: isin, quantity: "2", price: price&.to_s, price_currency: currency, price_source: "ticker",
        price_observed_at: 3.hours.ago.iso8601 }.merge(listing).stringify_keys
    end

    def cache(rows, at: 1.hour.ago)
      @portfolio.reload.update!(last_positions_sync: at, holdings_snapshot_complete: true, raw_positions_payload: rows)
    end

    def holding(security, date:, price: 21, **attrs)
      @wallet.holdings.create!(security: security, date: date, qty: 2, price: price, amount: price * 2,
        currency: "EUR", account_provider: @portfolio.account_provider, **attrs)
    end

    def process
      TradeRepublicAccount::Processor.new(@portfolio.reload).process
    end

    def local_sync
      Account::Syncer.new(@wallet.reload).perform_sync(Sync.new)
    end

    def history
      [ @wallet.holdings.where(date: ...Date.current), @wallet.balances.where(date: ...Date.current), @wallet.entries.where(date: ...Date.current), @wallet.trades ]
        .map { |scope| scope.order(:id).map(&:attributes) }
    end

    def financial(wallet)
      [ wallet.reload.attributes, *[ wallet.holdings, wallet.balances, wallet.entries, wallet.trades ].map { |scope| scope.order(:id).map(&:attributes) } ]
    end
end
