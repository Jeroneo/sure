require "test_helper"

class TradeRepublicProtectedExecutionReplayTest < ActiveSupport::TestCase
  setup do
    travel_to Time.utc(2026, 11, 28, 18)
    @item = trade_republic_items(:configured_item)
    @portfolio = trade_republic_accounts(:main_account)
    @wallet = @item.family.accounts.create!(name: "Execution replay", currency: "EUR", balance: 0, accountable: Investment.new)
    @portfolio.ensure_account_provider!(@wallet)
    @security = Security.create!(ticker: "DE000TREPLAY2", name: "Replay Fund", offline: true)
    @portfolio.update!(holdings_snapshot_complete: true, last_positions_sync: 4.hours.ago, raw_positions_payload: [
      { isin: @security.ticker, name: @security.name, quantity: "2", price: "40", price_currency: "EUR",
        price_source: "ticker", price_observed_at: 4.hours.ago.iso8601 }
    ])
    Account::Syncer.any_instance.stubs(:import_market_data)
    @event = execution("retained")
    replay(@event)
    @entry = @wallet.entries.where(entryable_type: "Trade").sole
    assert_equal [ 3, 120 ], [ @wallet.current_holdings.sole.qty, @wallet.reload.balance ]
  end

  teardown { travel_back }

  {
    excluded: { excluded: true }, edited: { user_modified: true }, import_locked: { import_locked: true },
    reconciled: { reconciled_at: Time.utc(2026, 11, 28, 17) }, entry_field_lock: { locked_attributes: { name: "2026-11-28T17:00:00Z" } },
    trade_field_lock: {}
  }.each do |protection, attrs|
    test "#{protection} preserves the entire native execution on equivalent broker replay" do
      @entry.update!(name: "Local name", notes: "Local notes", **attrs)
      native = @entry.entryable
      native.update!(investment_activity_label: "Other", extra: native.extra.merge("local" => { "origin" => "reviewed" }))
      native.lock_attr!(:extra) if protection == :trade_field_lock
      before = ledger_state
      equivalent = @event.deep_merge(timestamp: "2026-11-28T16:00:00.123456+01:00",
        detail: { name: "New broker display name", fees: "1.000", taxes: "0.00" })

      2.times do |i|
        travel 1.minute
        replay(equivalent)
        assert_equal before, ledger_state, "protected rows changed on replay #{i + 1}"
        assert_equal [ 3, 120 ], [ @wallet.current_holdings.sole.qty, @wallet.reload.balance ]
      end
    end
  end

  {
    quantity: [ {}, { qty: 2 } ],
    fee: [ {}, { fee: 2 } ],
    date: [ { date: Date.new(2026, 11, 27) }, {} ],
    amount: [ { amount: 42 }, {} ],
    price: [ {}, { price: 41 } ],
    trade_currency: [ {}, { currency: "USD" } ],
    entry_currency: [ { currency: "USD" }, {} ]
  }.each do |field, (entry_attrs, trade_attrs)|
    test "a protected native #{field} conflict refuses publication without overwriting history" do
      @entry.update!(**entry_attrs, user_modified: true)
      @entry.entryable.update!(**trade_attrs) if trade_attrs.any?
      assert_refused(@event)
    end
  end

  test "contradictory retained tax or instrument provenance cannot be replaced" do
    @entry.entryable.lock_attr!(:extra)
    assert_refused(@event.deep_merge(detail: { taxes: "2" }))
    other = Security.create!(ticker: "DE000TREPLAY3", name: "Different Fund", offline: true)
    assert_refused(@event.deep_merge(detail: { isin: other.ticker }))
  end

  test "protected legacy executions are not backfilled with broker provenance" do
    @entry.update!(import_locked: true)
    @entry.entryable.update!(extra: { "local" => { "origin" => "legacy" } })
    before = ledger_state
    replay(@event)
    assert_equal before, ledger_state
    assert_equal [ 3, 120 ], [ @wallet.current_holdings.sole.qty, @wallet.reload.balance ]
  end

  test "exact unprotected replay is a ledger no-op and a provider correction updates the same IDs" do
    before = ledger_state
    trade_id = @entry.entryable_id
    travel 1.minute
    replay(@event)
    assert_equal before, ledger_state

    corrected = @event.deep_merge(detail: { quantity: "2", price: "45", amount: "92", fees: "2.00", name: "Corrected broker name" })
    replay(corrected)
    entry = @wallet.entries.where(entryable_type: "Trade").sole
    assert_equal [ @entry.id, trade_id, Date.current, 92 ], [ entry.id, entry.entryable_id, entry.date, entry.amount ]
    assert_equal [ 2, 45, 2 ], [ entry.entryable.qty, entry.entryable.price, entry.entryable.fee ]
    assert_equal [ @event[:timestamp], "2.00", "Corrected broker name" ], entry.entryable.extra.fetch("trade_republic").values_at("executed_at", "fees", "provider_name")
    assert_equal [ 4, 160 ], [ @wallet.current_holdings.sole.qty, @wallet.reload.balance ]
    after = ledger_state
    travel 1.minute
    replay(corrected)
    assert_equal after, ledger_state
  end

  private
    def execution(id)
      { id: id, timestamp: "2026-11-28T15:00:00.123456Z", category: "orderExecution", eventType: "TRADE_EXECUTED",
        detail: { isin: @security.ticker, name: @security.name, quantity: "1", price: "40", amount: "41", currency: "EUR", fees: "1.00", taxes: "0" } }
    end

    def replay(*events)
      @portfolio.update!(raw_timeline_payload: events)
      TradeRepublicAccount::Processor.new(@portfolio.reload, exchange_securities: {}).process
    end

    def assert_refused(event)
      before = financial_state
      # A valid sibling execution is written first and must roll back with the refusal.
      error = assert_raises(Provider::TradeRepublicClient::MalformedResponse) { replay(execution("earlier-sibling"), event) }
      assert_match(/Trade Republic .*execution.*retained/i, error.message)
      assert_equal before, financial_state
    end

    def ledger_state
      [ @wallet.entries, @wallet.trades ].map { |scope| scope.order(:id).map(&:attributes) }
    end

    def financial_state
      ledger_state + [ @wallet.reload.attributes, @wallet.holdings.order(:id).map(&:attributes), @wallet.balances.order(:id).map(&:attributes),
        @portfolio.reload.position_snapshot ]
    end
end
