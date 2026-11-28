require "test_helper"
require_relative "../support/coinbase_roster_fixture"

class CoinbaseHistoryLineageTest < ActiveSupport::TestCase
  setup do
    travel_to Time.utc(2026, 11, 27, 18)
    @wallet = families(:empty).accounts.create!(name: "Lineage wallet", currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
    @item = @wallet.family.coinbase_items.create!(name: "Lineage fixture", api_key: "fixture", api_secret: "fixture")
    @source = @item.coinbase_accounts.create!(name: "BTC", account_id: "lineage-btc", currency: "BTC")
    @wallet.account_providers.create!(provider: @source)
    @security = Security.create!(ticker: "BTCEUR", exchange_operating_mic: "BNCX", offline: false)
    @market = CoinbaseCloseProviderFixture.new
    @market.record(@security.ticker, day(24) => 40, day(25) => 70, day(26) => 65)
    @roster = CoinbaseRosterFixture.new(@item, primary: @source)
  end

  test "closed history rejects a protected native date drift before any derived write" do
    Time.use_zone("America/Los_Angeles") do
      buy = activity("buy", 24, "1", "40").merge("created_at" => "2026-11-23T16:30:00-08:00")
      publish_current([ buy ])
      entry = @wallet.entries.trades.sole
      assert_equal day(24), entry.date, "the accepted source instant uses its UTC date"
      complete_child
      assert_equal [ 0, 30, 25, 40 ], gains

      entry.update!(date: day(25), excluded: true)
      assert_predicate entry, :protected_from_sync?
      trade_before = entry.trade.attributes
      before = projection
      writes = []
      observe = ->(*args) do
        sql = args.last.fetch(:sql)
        writes << sql if sql.match?(/\b(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM)\s+"(?:holdings|balances|security_prices|coinbase_accounts)"/i)
      end
      child = ActiveSupport::Notifications.subscribed(observe, "sql.active_record") { run_child }
      assert_predicate child, :failed?, child.error
      assert_match(/native.*date/i, child.error)
      assert_empty writes
      assert_equal before, projection
      assert_equal day(25), entry.reload.date
      assert_equal trade_before, entry.trade.reload.attributes
      historical = series("EUR").values.select { |point| point.date < day(27) }
      assert_equal (24..26).map { |n| [ day(n), nil ] }, historical.map { |point| [ point.date, point.value&.amount ] }
    end
  end

  test "backdated activity that leaves current quantity unchanged withholds stale gains until a successful closed replay" do
    buy = activity("buy", 24, "1", "40")
    publish_current([ buy ])
    complete_child
    assert_equal [ 0, 30, 25, 40 ], gains
    before = projection

    # Close the old lot and reopen at a new basis on the same historical day.
    publish_current([ buy, activity("sell", 25, "-1", "55", hour: 10), activity("buy", 25, "1", "60", hour: 11) ])
    assert_equal 3, @wallet.trades.count
    assert_equal 1, @wallet.holdings.find_by!(date: day(27)).qty
    assert_equal before, projection
    assert_equal [ nil, nil, nil, 20 ], gains

    @market.record(@security.ticker, day(25) => nil)
    child = run_child
    assert_predicate child, :failed?
    assert_match(/closed quote unavailable/, child.error)
    assert_equal before, projection
    assert_equal [ nil, nil, nil, 20 ], gains

    @market.record(@security.ticker, day(25) => 70)
    complete_child
    assert_equal [ 0, 10, 5, 20 ], gains
    complete_child
    assert_equal [ 0, 10, 5, 20 ], gains
  end

  test "closed gains are bound to the published holding and independent of reporting-only edits" do
    reward = activity("staking_reward", 24, "1", "40").except("staking_reward")
    publish_current([ reward ])
    complete_child
    assert_equal [ 40, 70, 65, 80 ], gains
    @wallet.entries.trades.sole.update!(notes: "User note")
    assert_equal [ 40, 70, 65, 80 ], gains

    projection_row = @wallet.holdings.find_by!(date: day(25))
    projection_row.update_columns(price: 91, amount: 91)
    assert_equal [ 40, nil, 65, 80 ], gains
    complete_child
    assert_equal [ 40, 70, 65, 80 ], gains
  end

  test "closed gains withhold when the source history is no longer complete" do
    publish_current([ activity("buy", 24, "1", "40") ])
    complete_child
    assert_equal [ 0, 30, 25, 40 ], gains

    snapshot = @source.reload.raw_transactions_payload
    @source.update!(raw_transactions_payload: snapshot.merge("transactions_complete" => false))
    assert_equal [ nil, nil, nil, 40 ], gains
    @source.update!(raw_transactions_payload: snapshot)
    assert_equal [ 0, 30, 25, 40 ], gains
  end

  test "foreign display gains need usable directional FX but an exact zero does not" do
    publish_current([ activity("buy", 24, "1", "40") ])
    complete_child
    assert_equal [ 0, 30, 25, 40 ], gains
    ExchangeRate.create!(from_currency: "CHF", to_currency: "EUR", date: day(25), rate: 2)
    foreign = series("CHF")
    assert_equal [ 0, nil, nil, nil ], foreign.map { |point| point.value&.amount }
    assert_equal "CHF", foreign.first.value.currency.iso_code
    assert_nil foreign.trend
    assert_nil foreign.last.trend

    rate = ExchangeRate.create!(from_currency: "EUR", to_currency: "CHF", date: day(24), rate: 2)
    assert_equal [ 0, 60, 50, 80 ], series("CHF").map { |point| point.value&.amount }
    rate.destroy!
    assert_equal [ 0, nil, nil, nil ], series("CHF").map { |point| point.value&.amount }
  end

  test "an unchanged parent refresh retains the published closed gains and witness" do
    rows = [ activity("buy", 24, "1", "40") ]
    prepare_parent_history(rows)
    witness = @source.reload.raw_transactions_payload.fetch(CoinbaseAccount::ClosedHistoryLineage::KEY)
    before = projection
    assert_equal [ 0, 30, 25, 40 ], gains

    refresh_parent(rows)

    assert_equal witness, @source.reload.raw_transactions_payload[CoinbaseAccount::ClosedHistoryLineage::KEY]
    assert_equal before, projection
    assert_equal [ 0, 30, 25, 40 ], gains
  end

  test "a changed parent refresh keeps the old witness without authorizing stale closed gains" do
    buy = activity("buy", 24, "1", "40")
    prepare_parent_history([ buy ])
    witness = @source.reload.raw_transactions_payload.fetch(CoinbaseAccount::ClosedHistoryLineage::KEY)
    before = projection

    refresh_parent([ buy, activity("sell", 25, "-1", "55", hour: 10), activity("buy", 25, "1", "60", hour: 11) ])

    assert_equal witness, @source.reload.raw_transactions_payload[CoinbaseAccount::ClosedHistoryLineage::KEY]
    assert_equal before, projection
    assert_equal [ nil, nil, nil ], gains.first(3)
    # Cache acquisition alone does not publish newly accepted native trades.
    CoinbaseAccount::Processor.new(@source.reload).process
    assert_equal 3, @wallet.trades.count
    complete_child
    assert_equal [ 0, 10, 5 ], gains.first(3)
  end

  private
    def prepare_parent_history(rows)
      publish_current(rows)
      payload = @source.reload.raw_transactions_payload
      @source.update!(raw_transactions_payload: payload.merge(CoinbaseItem::FxImporter::EVIDENCE_KEY => []))
      complete_child
    end

    def refresh_parent(rows)
      provider = mock("Coinbase parent refresh")
      listing = @roster.listing([ @source.reload.raw_payload ])
      provider.stubs(:get_accounts).with(budget: anything).returns(listing)
      listing.each do |wallet|
        transactions = wallet.fetch("id") == @source.account_id ? rows.map { |row| row.except("source_wallet_id", "source_currency") } : []
        provider.stubs(:get_transactions).with(wallet.fetch("id"), limit: nil, budget: anything).returns(transactions)
      end
      CoinbaseItem::Importer.new(@item.reload, coinbase_provider: provider).import
    end

    def day(n) = Date.new(2026, 11, n)

    def money(amount, currency = "EUR") = { "amount" => amount, "currency" => currency }

    def activity(type, n, quantity, value, hour: 12)
      { "id" => "#{type}-#{n}", "type" => type, "status" => "completed", "created_at" => "#{day(n)}T#{hour}:00:00Z",
        "source_wallet_id" => @source.account_id, "source_currency" => "BTC",
        "amount" => money(quantity, "BTC"), "native_amount" => money(value),
        type => { "subtotal" => money(value), "total" => money(value), "fee" => money("0") } }
    end

    def publish_current(rows)
      listing = { "id" => @source.account_id, "balance" => money("1", "BTC"), "native_balance" => money("80") }
      @source.update!(current_balance: 1, raw_payload: listing)
      @roster.cache!(@source, listing: @roster.listing([ listing ]), rows: rows)
      CoinbaseAccount::Processor.new(@source.reload).process
    end

    def run_child
      child = @wallet.reload.sync_later(parent_sync: @item.syncs.create!)
      SyncJob.perform_now(child)
      child.reload
    end

    def complete_child
      child = run_child
      assert_predicate child, :completed?, child.error
    end

    def projection
      [ @wallet.holdings.where(date: ...day(27)), @wallet.balances.where(date: ...day(27)), @security.prices.where(date: ...day(27)) ]
        .map { |relation| relation.reorder(:id).map(&:attributes) }
    end

    def series(currency)
      period = Period.custom(start_date: day(24), end_date: day(27))
      Balance::ChartSeriesBuilder.new(account_ids: [ @wallet.id ], currency: currency, period: period).gains_series
    end

    def gains
      period = Period.custom(start_date: day(24), end_date: day(27))
      Account.find(@wallet.id).balance_series(period: period, view: :gains).map { |point| point.value&.amount }
    end
end
