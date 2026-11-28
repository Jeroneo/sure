require "test_helper"
require_relative "../support/coinbase_roster_fixture"

class CoinbaseMissingHistoryGainTest < ActiveSupport::TestCase
  setup do
    travel_to Time.utc(2026, 11, 27, 18)
    @wallet = families(:empty).accounts.create!(name: "Chart Bitcoin", currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
    @item = @wallet.family.coinbase_items.create!(name: "Chart fixture", api_key: "fixture", api_secret: "fixture")
    @source = @item.coinbase_accounts.create!(name: "BTC", account_id: "chart-btc", currency: "BTC")
    @link = @wallet.account_providers.create!(provider: @source)
    @security = Security.create!(ticker: "BTCEUR", exchange_operating_mic: "BNCX", offline: false)
    @market = CoinbaseCloseProviderFixture.new
  end

  test "accepted acquisition and today's holding do not fill missing closed gains" do
    publish_current(1, [ activity("buy", 24, "1") ])
    assert_equal [ day(27), @link.id, 80.to_d ], @wallet.holdings.sole.attributes.values_at("date", "account_provider_id", "amount")
    assert_equal "buy-24", @wallet.trades.sole.extra.dig("coinbase", "accepted_facts_v1", "id")

    @market.record(@security.ticker, day(24) => 40, day(26) => 65)
    child = run_child
    assert_predicate child, :failed?
    assert_match(/closed quote unavailable.*#{day(25)}/, child.error)
    assert_requested @market.request, times: 1
    assert_equal [ day(27) ], @wallet.holdings.pluck(:date)

    assert_equal [ [ day(23), 0 ] ], points(23..23), "no position before accepted activity"
    failed = gains(24..27)
    assert_equal (24..27).map { |n| day(n) }.zip([ nil, nil, nil, 40 ]), failed.map { |p| [ p.date, p.value&.amount ] }
    assert_nil failed.trend
    assert_nil failed.last.trend

    @market.record(@security.ticker, day(25) => 70)
    child = run_child
    assert_predicate child, :completed?, child.error
    assert_equal (24..27).map { |n| day(n) }.zip([ 0, 30, 25, 40 ]), points(24..27)
    @wallet.holdings.find_by!(date: day(25)).destroy!
    assert_equal (24..27).map { |n| day(n) }.zip([ 0, nil, 25, 40 ]), points(24..27), "an earlier close is not this day's close"
    assert_requested @market.request, times: 2
  end

  test "accepted activity also establishes missing history when there is no holding at all" do
    publish_current(0, [ activity("buy", 24, "1"), activity("sell", 25, "-1") ])
    assert_empty @wallet.holdings
    assert_equal [ [ day(24), nil ], [ day(25), nil ] ], points(24..25)

    @market.record(@security.ticker, day(24) => 70)
    child = run_child
    assert_predicate child, :completed?, child.error
    assert_equal 0.to_d, @wallet.holdings.find_by!(date: day(25)).qty
    assert_equal [ [ day(24), 30 ], [ day(25), 0 ], [ day(26), 0 ] ], points(24..26)
  end

  test "only a source-backed calculated zero basis carries verified reward gain" do
    reward = activity("staking_reward", 26, "1").except("staking_reward")
    publish_current(1, [ reward ])
    @market.record(@security.ticker, day(26) => 70)
    child = run_child
    assert_predicate child, :completed?, child.error
    assert_equal [ [ 0, "calculated" ], [ 0, "calculated" ] ], @wallet.holdings.order(:date).pluck(:cost_basis, :cost_basis_source)
    assert_equal [ [ day(26), 70 ], [ day(27), 80 ] ], points(26..27)

    current = @wallet.holdings.find_by!(date: day(27))
    current.update!(cost_basis_source: "provider")
    assert_equal [ [ day(26), 70 ], [ day(27), nil ] ], points(26..27), "a generic provider zero does not verify basis"
    current.update!(cost_basis_source: "calculated")
    trade = @wallet.trades.sole
    trade.extra.fetch("coinbase").delete("accepted_facts_v1")
    trade.save!
    assert_equal [ [ day(26), nil ], [ day(27), nil ] ], points(26..27), "a calculated tag alone does not verify basis"
  end

  private
    def day(n) = Date.new(2026, 11, n)

    def money(amount, currency = "EUR") = { "amount" => amount, "currency" => currency }

    def activity(type, n, quantity)
      { "id" => "#{type}-#{n}", "type" => type, "status" => "completed", "created_at" => "#{day(n)}T12:00:00Z",
        "source_wallet_id" => @source.account_id, "source_currency" => "BTC",
        "amount" => money(quantity, "BTC"), "native_amount" => money("40"),
        type => { "subtotal" => money("40"), "total" => money("40"), "fee" => money("0") } }
    end

    def publish_current(quantity, rows)
      listing = { "id" => @source.account_id, "balance" => money(quantity.to_s, "BTC"), "native_balance" => money("80") }
      @source.update!(current_balance: quantity, raw_payload: listing)
      roster = CoinbaseRosterFixture.new(@item, primary: @source)
      roster.cache!(@source, listing: roster.listing([ listing ]), rows: rows)
      CoinbaseAccount::Processor.new(@source.reload).process
    end

    def run_child
      child = @wallet.reload.sync_later(parent_sync: @item.syncs.create!)
      SyncJob.perform_now(child)
      child.reload
    end

    def gains(days)
      period = Period.custom(start_date: day(days.first), end_date: day(days.last))
      Account.find(@wallet.id).balance_series(period: period, view: :gains)
    end

    def points(days)
      gains(days).map { |point| [ point.date, point.value&.amount ] }
    end
end
