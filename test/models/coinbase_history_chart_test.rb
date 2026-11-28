require "test_helper"

class CoinbaseHistoryChartTest < ActiveSupport::TestCase
  include BalanceTestHelper

  setup do
    travel_to Time.utc(2026, 11, 27, 18)
    @family = families(:empty)
    @family.update!(currency: "EUR")
    @coinbase_item = @family.coinbase_items.create!(name: "Chart fixture", api_key: "fixture-key", api_secret: "fixture-secret")
    @security = Security.create!(ticker: "ETHEUR", exchange_operating_mic: "BNCX", offline: true)
  end

  test "the actual account reader keeps the first Coinbase close but keeps ordinary provider inception behavior" do
    coinbase = coinbase_wallet
    other = other_provider_wallet
    legacy_coinbase = coinbase_wallet(asset: "ADA")
    [ coinbase, other, legacy_coinbase ].each do |wallet|
      wallet.entries.create!(name: "First provider activity", date: day(24), amount: 140, currency: "EUR",
        source: wallet.provider_name, entryable: Transaction.new)
      (24..27).zip([ 180, 200, 220, 240 ]).each do |n, amount|
        create_balance(account: wallet, date: day(n), balance: amount, cash_balance: 0)
      end
    end

    assert_equal [ [ day(24), 180 ], [ day(25), 200 ], [ day(26), 220 ], [ day(27), 240 ] ],
      points(coinbase.balance_series(period: period(23..27)))
    [ other, legacy_coinbase ].each do |wallet|
      assert_equal [ [ day(24), 0 ], [ day(25), 200 ], [ day(26), 220 ], [ day(27), 240 ] ],
        points(wallet.balance_series(period: period(23..27)))
    end

    assert_equal [ [ day(25), 200 ], [ day(27), 240 ] ],
      points(coinbase.balance_series(period: period(23..27), interval: "2 days"))
    assert_equal [ [ day(24), 0 ], [ day(25), 200 ], [ day(27), 240 ] ],
      points(other.balance_series(period: period(23..27), interval: "2 days"))
  end

  test "account chart reader and JSON keep unavailable points and comparisons distinct from known zero and gain" do
    wallet = coinbase_wallet
    add_first_trade(wallet, 23, qty: 1)
    add_holding(wallet, 23, qty: 1, price: 20, basis: nil)
    add_holding(wallet, 24, qty: 1, price: 40, basis: 40)
    add_holding(wallet, 25, qty: 1, price: 70, basis: 40)
    add_holding(wallet, 26, qty: 2, price: 60, basis: nil) # a new unsupported lot invalidates the old basis
    add_holding(wallet, 27, qty: 0, price: 70, basis: nil)
    reader = chart(wallet, 22..27)

    assert_equal (23..27).map { |n| day(n) }.zip([ nil, 0, 30, nil, 0 ]), points(reader.series)
    assert_nil reader.trend, "an unavailable start is not a zero comparison baseline"
    assert_equal [ nil, nil, 30, nil, nil ], reader.series.values.map { |point| point.trend&.value&.amount }
    assert_equal Money.new(0, "EUR"), reader.gains_money

    payload = JSON.parse(reader.series.to_json)
    assert_nil payload.fetch("trend")
    assert_equal [ nil, 0, 30, nil, 0 ], payload.fetch("values").map { |point| point.fetch("value")&.fetch("amount")&.to_d }
    assert_equal [ nil, nil, 30, nil, nil ], payload.fetch("values").map { |point| point.fetch("trend")&.fetch("value")&.fetch("amount")&.to_d }
    assert_equal Money.new(30, "EUR"), chart(wallet, 23..25).gains_money
    assert_nil chart(wallet, 24..26).series.trend, "an unavailable end has no comparison either"
  end

  test "an unknown open Coinbase position invalidates the aggregate rather than reporting a known subtotal" do
    wallet = coinbase_wallet
    known = other_provider_wallet
    add_holding(wallet, 25, qty: 2, price: 60, basis: nil)
    add_holding(wallet, 27, qty: 0, price: 70, basis: nil)
    add_holding(known, 25, qty: 5, price: 20, basis: 10)

    assert_equal [ 50, 50, 50 ], gains(known).map { |point| point.value.amount }
    combined = gains(known, wallet)
    assert_equal [ nil, nil, 50 ], combined.map { |point| point.value&.amount }
    assert_nil combined.trend
    assert_nil combined.last.trend, "the known subtotal does not establish a previous total"
  end

  test "a closed balance alone does not authorize gains from an earlier provider observation" do
    wallet = coinbase_wallet
    link = wallet.account_providers.sole
    add_first_trade(wallet, 24, qty: 2)
    add_holding(wallet, 24, qty: 2, price: 90, basis: 70)
    retained = add_holding(wallet, 25, qty: 2, price: 130, basis: 70, account_provider: link)
    add_holding(wallet, 26, qty: 3, price: 110, basis: 80)
    add_holding(wallet, 27, qty: 3, price: 130, basis: 80, account_provider: link)
    create_balance(account: wallet, date: day(25), balance: 200, cash_balance: 0)

    original = retained.attributes
    assert_equal 200, wallet.balance_series(period: period(25..25)).last.value.amount
    assert_equal [ 40, nil, 90, 150 ], chart(wallet, 24..27).series.map { |point| point.value&.amount },
      "the retained 260 mark (or its basis and quantity combined with the 200 balance) is not a verified gain"
    assert_equal original, retained.reload.attributes
  end

  private
    def day(n)
      Date.new(2026, 11, n)
    end

    def period(days)
      Period.custom(start_date: day(days.first), end_date: day(days.last))
    end

    def points(series)
      series.values.map { |point| [ point.date, point.value&.amount ] }
    end

    def chart(wallet, days)
      UI::Account::Chart.new(account: wallet, period: period(days), view: "gains")
    end

    def gains(*wallets)
      Balance::ChartSeriesBuilder.new(account_ids: wallets.map(&:id), currency: "EUR", period: period(25..27)).gains_series
    end

    def coinbase_wallet(asset: "ETH")
      account = @family.accounts.create!(name: "Coinbase #{asset}", currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
      provider = @coinbase_item.coinbase_accounts.create!(name: asset, account_id: asset.downcase, currency: asset)
      account.account_providers.create!(provider: provider)
      account
    end

    def other_provider_wallet
      account = @family.accounts.create!(name: "CoinStats", currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
      item = @family.coinstats_items.create!(name: "CoinStats", api_key: "fixture-key")
      account.account_providers.create!(provider: item.coinstats_accounts.create!(name: "Wallet", currency: "EUR"))
      account
    end

    def add_holding(wallet, n, qty:, price:, basis:, account_provider: nil)
      wallet.holdings.create!(security: @security, date: day(n), qty: qty, price: price, amount: qty * price,
        currency: "EUR", cost_basis: basis, cost_basis_source: basis && "calculated", account_provider: account_provider)
    end

    def add_first_trade(wallet, n, qty:)
      wallet.entries.create!(date: day(n), name: "First Coinbase trade", currency: "EUR", amount: 70 * qty, source: "coinbase",
        entryable: Trade.new(security: @security, qty: qty, price: 70, currency: "EUR", investment_activity_label: "Buy"))
    end
end
