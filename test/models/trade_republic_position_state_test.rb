require "test_helper"

class TradeRepublicPositionStateTest < ActiveSupport::TestCase
  setup do
    @provider_account = trade_republic_accounts(:main_account)
    @state = TradeRepublicAccount::PositionState.new(@provider_account)
    @first = Time.utc(2026, 11, 23, 10)
    @second = @first + 1.day
    @third = @second + 1.day
  end

  test "legacy empty state does not establish a trade baseline" do
    @provider_account.update!(holdings_snapshot_complete: true, last_positions_sync: @first)

    assert_empty @state.data
    assert_empty @state.portfolio
    assert_nil @state.observed_dates(security_ids: [ "new" ])["new"]
    refute @state.broker_price_current?("new", date: @first.to_date)
  end

  test "complete snapshots close missing positions and partial snapshots preserve the zeroes and baseline" do
    apply([ position("closed"), position("open") ], at: @first, complete: true, digest: "initial")
    apply([ position("open", qty: "3") ], at: @second, complete: true, digest: "closed")
    apply([ position("open", qty: "4") ], at: @third, complete: false, digest: "partial")

    reloaded = TradeRepublicAccount::PositionState.new(TradeRepublicAccount.find(@provider_account.id))
    assert_equal({ "closed" => BigDecimal("0"), "open" => BigDecimal("4") }, reloaded.portfolio)
    assert_equal({ "closed" => @second.to_date, "open" => @third.to_date, "first_buy" => @second.to_date },
      reloaded.observed_dates(security_ids: [ "first_buy" ]))
    assert_equal @second.iso8601, reloaded.data["complete_observed_at"]
    assert_equal 1, reloaded.data["version"]

    copy = reloaded.data
    copy["positions"]["open"]["qty"] = "99"
    assert_equal BigDecimal("4"), reloaded.portfolio["open"]
  end

  test "an empty complete snapshot establishes a zero baseline for the first buy" do
    apply([ position("closed") ], at: @first, complete: true, digest: "initial")
    apply([], at: @second, complete: true, digest: "empty")
    apply([ position("partial") ], at: @third, complete: false, digest: "partial")

    assert_equal({ "closed" => BigDecimal("0"), "partial" => BigDecimal("2.5") }, @state.portfolio)
    assert_equal({ "closed" => @second.to_date, "partial" => @third.to_date, "first_buy" => @second.to_date },
      @state.observed_dates(security_ids: [ "first_buy" ]))
  end

  test "a partial quantity observation can carry an older broker price without refreshing it" do
    apply([ position("open", price_observed_at: "2026-11-23T11:00:00+01:00") ], at: @first, complete: true, digest: "quoted")
    apply([ position("open", qty: "3", price_observed_at: nil), position("unquoted") ], at: @second, complete: false, digest: "partial")

    row = @state.data["positions"]["open"]
    assert_equal "3.0", row["qty"]
    assert_equal "101.25", row["price"]
    assert_equal "98.75", row["cost_basis"]
    assert_equal "EUR", row["currency"]
    assert_equal @second.iso8601, row["observed_at"]
    assert_equal @first.iso8601, row["price_observed_at"]
    assert @state.broker_price_current?("open", date: @first.to_date)
    refute @state.broker_price_current?("open", date: @second.to_date)
    refute @state.broker_price_current?("unquoted", date: @second.to_date)

    apply([ position("open", price_observed_at: @third.in_time_zone) ], at: @third, complete: false, digest: "fresh_quote")

    assert @state.broker_price_current?("open", date: @third.to_date)
    refute @state.broker_price_current?("open", date: @first.to_date)
  end

  test "a writer with a stale record merges into the persisted state" do
    stale = TradeRepublicAccount::PositionState.new(TradeRepublicAccount.find(@provider_account.id))
    apply([ position("first") ], at: @first, complete: true, digest: "first")
    stale.apply!(positions: [ position("second") ], observed_at: @second, complete: false, payload_digest: "second")

    assert_equal %w[first second], stale.portfolio.keys.sort
    assert_equal @first.to_date, stale.observed_dates(security_ids: [ "future" ])["future"]
  end

  test "replaying the same digest and normalized positions is a no-op" do
    rows = [ position("a", price_observed_at: @first), position("b") ]
    apply(rows, at: @first, complete: true, digest: "same")
    before = @provider_account.reload.attributes

    travel 2.days do
      replay = [ position("b", qty: "2.500").stringify_keys,
                 position("a", price_observed_at: "2026-11-23T11:00:00+01:00") ]
      apply(replay, at: @second.iso8601, complete: true, digest: "same")
    end

    assert_equal before, @provider_account.reload.attributes
  end

  test "a reused digest cannot bind different positions or completeness" do
    apply([ position("open") ], at: @first, complete: true, digest: "same")
    before = @provider_account.reload.attributes

    assert_raises(ArgumentError) { apply([ position("open", qty: "3") ], at: @second, complete: true, digest: "same") }
    assert_raises(ArgumentError) { apply([ position("open") ], at: @second, complete: false, digest: "same") }
    assert_equal before, @provider_account.reload.attributes
  end

  test "invalid observations are rejected without partially writing" do
    apply([ position("existing") ], at: @first, complete: true, digest: "initial")
    before = @provider_account.reload.attributes

    bad_rows = [ nil, position(nil), position(" "), position("invalid", qty: nil),
                 position("invalid", qty: "malformed"), position("invalid", qty: "NaN"),
                 position("invalid", qty: Float::INFINITY), position("invalid", qty: "-0.01"),
                 position("invalid", price_observed_at: "yesterday") ]
    bad_rows.each do |row|
      assert_raises(ArgumentError) { apply([ position("valid"), row ], at: @second, complete: false, digest: "invalid") }
    end
    assert_raises(ArgumentError) { apply([ position("duplicate"), position("duplicate") ], at: @second, complete: true, digest: "invalid") }
    [ nil, "2026-02-30T10:00:00Z", @second.to_date, "yesterday" ].each do |at|
      assert_raises(ArgumentError) { apply([], at: at, complete: true, digest: "invalid") }
    end
    assert_equal before, @provider_account.reload.attributes
  end

  private
    def apply(rows, at:, complete:, digest:)
      @state.apply!(positions: rows, observed_at: at, complete: complete, payload_digest: digest)
    end

    def position(security_id, qty: "2.5", price_observed_at: nil)
      { security_id: security_id, qty: qty, price: "101.25", currency: "EUR", cost_basis: "98.75", price_observed_at: price_observed_at }
    end
end
