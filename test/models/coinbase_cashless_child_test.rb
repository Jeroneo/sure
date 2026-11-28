require "test_helper"
require_relative "../support/coinbase_roster_fixture"

class CoinbaseCashlessChildTest < ActiveSupport::TestCase
  test "a previously accepted foreign settlement is not converted by the account child" do
    today = Time.current.utc.to_date
    sold = today.yesterday
    ticker = "BTCEUR"
    closes = { sold => 73 }
    market = CoinbaseCloseProviderFixture.new
    market.record(ticker, closes)
    family = families(:dylan_family)
    wallet = family.accounts.create!(name: "Legacy cashless Bitcoin", currency: "EUR", balance: 80, accountable: Crypto.new(subtype: "exchange"))
    item = family.coinbase_items.create!(name: "Legacy cashless wallet", api_key: "k", api_secret: "s")
    source = item.coinbase_accounts.create!(name: "BTC", account_id: "legacy-cashless-btc", currency: "BTC")
    link = AccountProvider.create!(account: wallet, provider: source)
    security = Security.create!(ticker: ticker, exchange_operating_mic: "BNCX", offline: false)
    legacy_entry = wallet.entries.create!(date: sold, name: "Sale", source: "coinbase", external_id: "coinbase_sell_legacy", amount: -300, currency: "CHF",
      entryable: Trade.new(security: security, qty: -1, currency: "CHF", price: 301, fee: 1, investment_activity_label: "Sell"))
    wallet.holdings.create!(date: today, security: security, account_provider: link, qty: 1, price: 80, amount: 80, currency: "EUR",
      external_id: "coinbase_#{source.account_id}_#{today}")
    security.prices.create!(date: sold, price: closes.fetch(sold), currency: "EUR")
    roster = CoinbaseRosterFixture.new(item, primary: source)
    broker = stub("Coinbase API")
    broker.stubs(:get_accounts).returns(roster.listing([
      { "id" => source.account_id, "balance" => money("1", "BTC"), "native_balance" => money("80", "EUR") }
    ]))
    buy = activity("buy", qty: "2", currency: "EUR", subtotal: "198", total: "200", fee: "2", at: sold.to_time(:utc) + 10.hours)
    sale = activity("sell", qty: "-1", currency: "CHF", subtotal: "301", total: "300", fee: "1", at: sold.to_time(:utc) + 12.hours)
    sale.fetch("sell")["id"] = "legacy"
    broker.stubs(:get_transactions).returns([])
    broker.stubs(:get_transactions).with(source.account_id, limit: nil, budget: anything).returns([ buy, sale ])
    CoinbaseItem.any_instance.stubs(:coinbase_provider).returns(broker)
    item.import_latest_coinbase_data(admitted_roster: roster.roster)
    CoinbaseAccount::Processor.new(source.reload).process
    accepted = legacy_entry.reload
    assert_equal [ "coinbase_sell_legacy", "CHF", -300.to_d, -1.to_d, 301.to_d ],
      [ accepted.external_id, accepted.currency, accepted.amount, accepted.entryable.qty, accepted.entryable.price ]
    assert_equal "sell", accepted.entryable.extra.dig("coinbase", "accepted_facts_v1", "id")
    accepted_rows = [ accepted.attributes, accepted.entryable.attributes ]
    ExchangeRate.where(from_currency: "CHF", to_currency: "EUR").delete_all
    ExchangeRate.expects(:provider).never

    child = wallet.sync_later(parent_sync: item.syncs.create!)
    SyncJob.perform_now(child)

    assert_predicate child.reload, :completed?, child.error
    assert_equal [ 73.to_d, 0.to_d ], wallet.balances.find_by!(date: sold).attributes.values_at("end_non_cash_balance", "end_cash_balance")
    legacy_entry.reload
    assert_equal accepted_rows, [ legacy_entry.attributes, legacy_entry.entryable.attributes ]
    refute ExchangeRate.exists?(from_currency: "CHF", to_currency: "EUR")
    assert_requested market.request, times: 1
  end

  test "an ordinary Coinbase parent and child need acquisition FX but not foreign disposal settlement FX" do
    travel_to Time.zone.parse("2026-11-27 18:00:00") do
      buy_at = 2.days.ago
      sale_at = 1.day.ago
      ticker = "BTCEUR"
      closes = { buy_at.to_date => 66, sale_at.to_date => 73 }
      market = CoinbaseCloseProviderFixture.new
      market.record(ticker, closes)
      family = families(:dylan_family)
      family.update!(currency: "EUR")
      wallet = family.accounts.create!(name: "Cashless Bitcoin", currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
      item = family.coinbase_items.create!(name: "Cashless wallet", api_key: "k", api_secret: "s")
      roster = { "btc" => { "btc" => "BTC" }, "eth" => { "eth" => "ETH", "eth-base" => "ETH", "eth-staked" => "ETH2" },
        "sol" => { "sol" => "SOL", "sol-base" => "SOL" } }
      roster.each do |id, sources|
        asset = sources.fetch(id)
        account = id == "btc" ? wallet : family.accounts.create!(name: asset, currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
        source = item.coinbase_accounts.create!(name: asset, account_id: id, currency: asset)
        AccountProvider.create!(account: account, provider: source)
      end
      security = Security.create!(ticker: ticker, exchange_operating_mic: "BNCX", offline: false)
      closes.each { |date, price| security.prices.create!(date: date, price: price, currency: "EUR") }
      buy = activity("buy", qty: "2", currency: "USD", subtotal: "198", total: "200", fee: "2", at: buy_at)
      sale = activity("sell", qty: "-1", currency: "CHF", subtotal: "301", total: "300", fee: "1", at: sale_at)
      broker = stub("Coinbase API")
      empty = roster.values.reduce({}, :merge).map { |id, asset| { "id" => id, "balance" => money("0", asset) } }
      broker.stubs(:get_accounts).returns(empty)
      broker.stubs(:get_transactions).returns([])
      CoinbaseItem.any_instance.stubs(:coinbase_provider).returns(broker)
      item.import_latest_coinbase_data(admitted_roster: roster)
      broker.stubs(:get_accounts).returns(empty.map do |row|
        row["id"] == "btc" ? row.merge("balance" => money("1", "BTC"), "native_balance" => money("80", "EUR")) : row
      end)
      broker.stubs(:get_transactions).with("btc", limit: nil, budget: anything).returns([ buy, sale ])
      ExchangeRate.where(from_currency: %w[USD CHF], to_currency: "EUR").delete_all
      # Give the broad range importer no additional rates. The only genuine
      # foreign basis dependency is the purchase's exact day.
      stub_request(:get, %r{https://api\.frankfurter\.dev/v2/rates\?}).to_return do
        refute Thread.current[:exchange_rate_cache_only], "FX provider called while publishing"
        { body: "[]" }
      end
      acquire = stub_request(:get, "https://api.frankfurter.dev/v2/rates?base=USD&quotes=EUR&from=#{buy_at.to_date}&to=#{buy_at.to_date}")
        .to_return do
          refute Thread.current[:exchange_rate_cache_only], "FX provider called while publishing"
          { body: [ { date: buy_at.to_date.iso8601, base: "USD", quote: "EUR", rate: 0.8 } ].to_json }
        end

      ClimateControl.modify("EXCHANGE_RATE_PROVIDER" => "frankfurter", "FRANKFURTER_URL" => nil) do
        parent = item.sync_later
        SyncJob.perform_now(parent)
        refute parent.reload.failed?, parent.error
        assert_requested acquire, times: 1
        child = parent.children.find_by!(syncable: wallet)
        parent.children.each { |queued| SyncJob.perform_now(queued) }
        assert_predicate child.reload, :completed?, child.error
        assert_predicate parent.reload, :completed?, parent.error
      end

      # Closed replay independently revalidates the same acquisition FX.
      assert_requested acquire, times: 2
      assert_not_requested :get, %r{https://api\.frankfurter\.dev/v2/rates\?}, query: hash_including(base: "CHF", quotes: "EUR")
      assert ExchangeRate.exists?(from_currency: "USD", to_currency: "EUR", date: buy_at.to_date, rate: 0.8)
      refute ExchangeRate.exists?(from_currency: "CHF", to_currency: "EUR")
      current = wallet.holdings.find_by!(date: Date.current, security: security)
      assert_equal [ 1.to_d, 80.to_d, 80.to_d, 80.to_d ], [ current.qty, current.price, current.amount, current.cost_basis ]
      history = wallet.holdings.find_by!(date: sale_at.to_date, security: security)
      assert_equal [ 1.to_d, 73.to_d ], [ history.qty, history.amount ]
      persisted = wallet.entries.find_by!(external_id: "coinbase_txn_sell")
      assert_equal [ "CHF", -300.to_d, -1.to_d ], [ persisted.currency, persisted.amount, persisted.entryable.qty ]
      assert_equal 0, wallet.reload.cash_balance
      assert_equal [ 0.to_d ], wallet.balances.distinct.pluck(:end_cash_balance)
      assert_equal [ [ 0.to_d, 0.to_d ] ], wallet.balances.distinct.pluck(:cash_inflows, :cash_outflows)
      assert_requested market.request, times: 1
    end
  end

  private
    def money(amount, currency)
      { "amount" => amount, "currency" => currency }
    end

    def activity(type, qty:, currency:, subtotal:, total:, fee:, at:)
      { "id" => type, "type" => type, "status" => "completed", "created_at" => at.iso8601,
        "amount" => money(qty, "BTC"), "native_amount" => money(total, currency),
        type => { "subtotal" => money(subtotal, currency), "total" => money(total, currency), "fee" => money(fee, currency) } }
    end
end
