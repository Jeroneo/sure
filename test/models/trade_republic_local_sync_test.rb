require "test_helper"

class TradeRepublicLocalSyncTest < ActiveSupport::TestCase
  include ProviderTestHelper

  setup do
    @item = trade_republic_items(:configured_item)
    @provider = trade_republic_accounts(:main_account)
    @account = @item.family.accounts.create!(name: "TR Brokerage", currency: "EUR", balance: 50, accountable: Investment.new)
    @provider.ensure_account_provider!(@account)
  end

  test "expired account sync imports mapped market prices without touching activities or cash" do
    @item.update_columns(session_expires_at: 1.minute.ago)
    security = Security.create!(ticker: "TR-LOCAL.PA", name: "Fixture", logo_url: "https://example.test/fixture.svg",
      exchange_operating_mic: "XPAR", price_provider: "yahoo_finance")
    coin = Security.create!(ticker: "BTCEUR", name: "Bitcoin", logo_url: "https://example.test/coin.svg",
      exchange_operating_mic: "BNCX", price_provider: "binance_public")
    crypto = @item.family.accounts.create!(name: "TR Crypto", currency: "EUR", balance: 30, accountable: Crypto.new(subtype: "exchange"))
    crypto_provider = @item.trade_republic_accounts.create!(name: "TR Crypto", kind: "crypto", currency: "EUR")
    crypto_provider.ensure_account_provider!(crypto)
    observed = 1.hour.ago.iso8601
    @provider.update!(position_snapshot: {
      "version" => 1, "complete_observed_at" => observed, "all_positions_observed_at" => observed,
      "positions" => {
        security.id => { "qty" => "2", "observed_at" => observed, "price" => "10", "currency" => "EUR", "price_observed_at" => observed },
        coin.id => { "qty" => "1", "observed_at" => observed, "price" => "30", "currency" => "EUR", "price_observed_at" => observed, "crypto" => true }
      }
    })
    cash = @item.family.accounts.create!(name: "TR Cash", currency: "EUR", balance: 30, cash_balance: 30, accountable: Depository.new)
    trade_republic_accounts(:cash_account).ensure_account_provider!(cash)
    entry = cash.entries.create!(name: "User edited this deposit", date: Date.current, amount: -30, currency: "EUR",
      entryable: Transaction.new, source: "trade_republic", external_id: "trade_republic_event_deposit")
    cash.balances.create!(date: Date.current, currency: "EUR", balance: 30, cash_balance: 30)
    cash_before = [ cash.reload.attributes, entry.attributes, entry.entryable.attributes, cash.balances.sole.attributes ]
    sync = @account.syncs.create!

    Setting.stubs(:enabled_securities_providers).returns(%w[yahoo_finance binance_public])
    ExchangeRate.stubs(:provider).returns(nil) # Both fixture prices are in wallet currency.
    market_response_for(security, 40)
    market_response_for(coin, 70)
    Provider::TradeRepublicClient.expects(:new).never
    TradeRepublicAccount::Processor.expects(:new).never
    TradeRepublicAccount::ActivitiesProcessor.expects(:new).never
    TradeRepublicAccount::HoldingsProcessor.expects(:new).never
    Family.any_instance.expects(:auto_match_transfers!).never

    assert_no_difference [ "Entry.count", "Transaction.count", "Trade.count", "Transfer.count", "Valuation.count", "Sync.count" ] do
      syncer = Account::Syncer.new(@account)
      syncer.perform_sync(sync)
      syncer.perform_post_sync
    end
    assert_equal 80, @account.reload.balance
    assert_equal 70, crypto.reload.balance
    assert_equal 0, @account.cash_balance
    assert_equal 2, @account.holdings.find_by!(security: security, date: Date.current).qty
    assert_equal "market", @provider.reload.position_snapshot.dig("published_positions", security.id, "price_source")
    assert_equal "market_provisional", crypto_provider.reload.position_snapshot.dig("published_positions", coin.id, "price_source")
    assert coin.prices.find_by!(date: Date.current).provisional?
    assert_equal 40, security.prices.find_by!(date: Date.current).price
    assert_equal 70, coin.prices.find_by!(date: Date.current).price
    assert_equal cash_before, [ cash.reload.attributes, entry.reload.attributes, entry.entryable.attributes, cash.balances.reload.sole.attributes ]
  end

  test "legacy Plaid and SimpleFIN links keep the generic balance path" do
    plaid = plaid_accounts(:one)
    simplefin_item = @item.family.simplefin_items.create!(name: "Bridge", access_url: "https://example.test/simplefin")
    simplefin = simplefin_item.simplefin_accounts.create!(name: "Bridge account", account_type: "investment", currency: "EUR", current_balance: 25)

    { plaid_account_id: plaid.id, simplefin_account_id: simplefin.id }.each do |column, id|
      @account.update!(column => id)
      assert_not @provider.reload.positions_valued?
      assert_not @provider.local_valuation_retryable?
      @account.update!(column => nil)
      assert @provider.reload.positions_valued?
    end

    @account.update!(plaid_account_id: plaid.id)
    TradeRepublicAccount::BalanceMaterializer.expects(:new).never
    importer = mock(import_all: nil)
    Account::MarketDataImporter.expects(:new).with(@account).returns(importer)
    materializer = mock(materialize_balances: nil)
    Balance::Materializer.expects(:new).with(@account, strategy: :reverse, window_start_date: nil).returns(materializer)
    @account.family.expects(:auto_match_transfers!).with(account: @account)

    syncer = Account::Syncer.new(@account)
    syncer.perform_sync(@account.syncs.create!)
    syncer.perform_post_sync
  end

  test "generic provider links exclude dedicated valuation even with loaded associations" do
    @account.account_providers.load
    AccountProvider.create!(account: @account, provider: plaid_accounts(:one))

    assert_not @provider.positions_valued?
  end

  private
    def market_response_for(security, price)
      provider = mock(security.price_provider)
      Provider::Registry.any_instance.stubs(:get_provider).with(security.price_provider.to_sym).returns(provider)
      provider.expects(:fetch_security_prices)
        .with(symbol: security.ticker, exchange_operating_mic: security.exchange_operating_mic, start_date: anything, end_date: Date.current)
        .returns(provider_success_response([ Provider::SecurityConcept::Price.new(
          symbol: security.ticker, date: Date.current, price: price, currency: "EUR", exchange_operating_mic: security.exchange_operating_mic
        ) ]))
    end
end
