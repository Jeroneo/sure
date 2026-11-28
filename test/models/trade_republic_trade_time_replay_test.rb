require "test_helper"

class TradeRepublicTradeTimeReplayTest < ActiveSupport::TestCase
  setup do
    travel_to Time.utc(2026, 11, 27, 19)
    @item = trade_republic_items(:configured_item)
    @portfolio = trade_republic_accounts(:main_account)
    @cash = trade_republic_accounts(:cash_account)
    @wallet = link(@portfolio, Investment.new)
    @cash_wallet = link(@cash, Depository.new)
    @security = Security.create!(ticker: "DE000TREPLAY1", name: "Replay Fund", offline: true)
    @observed = Time.utc(2026, 11, 27, 5, 0, 0, 123_456)
    @after = "2026-11-26T23:00:00.123457-06:00"
    @event = execution("during-day", @after)
    @wallet.balances.create!(date: Date.yesterday, currency: "EUR", balance: 75, start_non_cash_balance: 75)
    @wallet.holdings.create!(date: Date.yesterday, currency: "EUR", qty: 2, price: 37.5, amount: 75,
      security: @security, account_provider: @portfolio.account_provider)
    @wallet.entries.create!(date: Date.yesterday, currency: "EUR", amount: 75, name: "Historical anchor",
      entryable: Valuation.new(kind: "reconciliation"))
    Account::Syncer.any_instance.stubs(:import_market_data)
  end

  teardown { travel_back }

  test "broker ingest survives real raw cap and valuation-only replay is a financial noop" do
    ingest(events: [ @event ])
    process_broker
    assert_publication(3, 120)
    ledger = @wallet.entries.where(entryable_type: "Trade").sole
    assert_equal "trade_republic_event_during-day", ledger.external_id
    assert_equal Date.current, ledger.date
    assert_equal 40, ledger.amount
    assert_equal 1, @cash_wallet.entries.where(entryable_type: "Transaction", external_id: ledger.external_id).count
    before = financial_state
    # The next fetch only has newer timeline rows; the position domain fails
    # independently so the retained broker observation is still the cutoff.
    fillers = Array.new(TradeRepublicItem::Importer::MAX_TIMELINE_EVENTS) do |i|
      { "id" => "new-#{i}", "timestamp" => "2026-11-27T06:00:00Z" }
    end
    ingest(events: fillers, position_status: "failed")
    assert_equal fillers.size, @portfolio.reload.raw_timeline_payload.size
    refute_includes @portfolio.raw_timeline_payload.pluck("id"), @event["id"]
    TradeRepublicAccount::ActivitiesProcessor.any_instance.expects(:process).never

    refresh_locally
    assert_publication(3, 120)
    assert_equal Time.iso8601(@after), Time.iso8601(ledger.entryable.reload.extra.dig("trade_republic", "executed_at"))
    assert_equal before, financial_state
    refresh_locally
    assert_equal before, financial_state
  end

  test "same-day legacy time can be ordered by a matched raw event without backfilling the ledger" do
    ingest(events: [])
    process_broker
    legacy_trade(@event["id"], Date.current)
    @portfolio.update!(raw_timeline_payload: [ @event ])
    rows = ledger_and_history
    refresh_locally
    assert_publication(3, 120)
    assert_equal rows, ledger_and_history
  end

  [ nil, "2026-11-27", "2026-11-27T05:00:01", "2026-11-27T24:00:00Z" ].each do |time|
    test "same-day legacy execution with #{time.inspect} preserves publication and reports ambiguity" do
      ingest(events: [])
      process_broker
      legacy_trade(@event["id"], Date.current)
      raw = time ? [ execution(@event["id"], time) ] : [ execution("different-id", @after) ]
      @portfolio.update!(raw_timeline_payload: raw)
      assert_refusal(/execution time.*during-day/i)
    end
  end

  test "conflicting raw times stay ambiguous even when the last duplicate agrees" do
    ingest(events: [])
    process_broker
    legacy_trade(@event["id"], Date.current)
    @portfolio.update!(raw_timeline_payload: [ @event, execution(@event["id"], "2026-11-27T04:00:00Z"), @event ])
    assert_refusal(/execution time.*during-day/i)
  end

  test "retained time and a contradictory raw time fail locally and cannot overwrite native provenance" do
    ingest(events: [ @event ])
    process_broker
    @portfolio.reload.update!(raw_timeline_payload: [ execution(@event["id"], "2026-11-27T04:59:59Z") ])
    assert_refusal(/execution time.*during-day/i)
    before = financial_state
    error = assert_raises(Provider::TradeRepublicClient::Error) { process_broker }
    assert_match(/execution time.*during-day/i, error.message)
    assert_equal before, financial_state
  end

  test "unambiguous dates and an instant exactly at the observation do not need guessed times" do
    ingest(events: [])
    process_broker
    legacy_trade("prior-day", Date.yesterday, qty: 11)
    legacy_trade("future-day", Date.tomorrow, qty: 11)
    legacy_trade("equal", Date.current, qty: 11)
    @portfolio.update!(raw_timeline_payload: [ execution("equal", @observed.iso8601(6), qty: 11) ])
    rows = ledger_and_history
    refresh_locally
    assert_publication(2, 80)
    assert_equal rows, ledger_and_history
  end

  test "a later-date legacy trade replays without intraday evidence" do
    ingest(events: [], observed: @observed - 1.day)
    process_broker
    legacy_trade("later-day", Date.current)
    rows = ledger_and_history
    refresh_locally
    assert_publication(3, 120)
    assert_equal rows, ledger_and_history
  end

  private
    def link(provider, accountable)
      wallet = @item.family.accounts.create!(name: provider.name, currency: "EUR", balance: 0, cash_balance: 0, accountable: accountable)
      provider.ensure_account_provider!(wallet)
      wallet
    end

    def execution(id, time, qty: 1)
      { "id" => id, "timestamp" => time, "category" => "orderExecution", "title" => @security.name,
        "eventType" => "TRADE_EXECUTED", "detail" => { "isin" => @security.ticker, "name" => @security.name,
          "quantity" => qty.to_s, "amount" => (qty * 40).to_s, "signed_amount" => (-qty * 40).to_s,
          "price" => "40", "currency" => "EUR" } }
    end

    def ingest(events:, observed: @observed, position_status: "success")
      data = {
        "account" => { "brokerage_account_id" => "DE1234", "currency" => "EUR" },
        "cash" => { "amount" => "100", "currency" => "EUR" },
        "domain_statuses" => { "account_metadata" => "success", "cash" => "success", "portfolio" => position_status, "timeline" => "success" },
        "positions" => [ { "isin" => @security.ticker, "name" => @security.name, "quantity" => "2", "price" => "40",
          "price_currency" => "EUR", "price_source" => "ticker", "price_observed_at" => observed.iso8601(6) } ],
        "positions_membership_complete" => position_status == "success", "positions_observed_at" => observed.iso8601(6), "events" => events
      }
      provider = mock
      provider.expects(:sync).returns(Provider::TradeRepublicClient::Result.new(data: data))
      TradeRepublicItem::Importer.new(@item, provider: provider).import
    end

    def process_broker
      TradeRepublicAccount::Processor.new(@portfolio.reload, exchange_securities: {}).process(cash: @cash.reload)
    end

    def refresh_locally
      Account::Syncer.new(@wallet.reload).perform_sync(stub)
    end

    def legacy_trade(id, date, qty: 1)
      @wallet.entries.create!(date: date, source: "trade_republic", external_id: "trade_republic_event_#{id}",
        currency: "EUR", name: id, amount: qty * 40, entryable: Trade.new(security: @security, currency: "EUR", qty: qty, price: 40,
          extra: { "trade_republic" => { "isin" => @security.ticker, "event_id" => id } }))
    end

    def assert_publication(quantity, total)
      assert_equal quantity, @wallet.current_holdings.sole.qty
      assert_equal total, @wallet.reload.balance
      assert_equal total, @wallet.balances.find_by!(date: Date.current).balance
      assert_equal 0, @wallet.cash_balance
      assert_equal 100, @cash_wallet.reload.balance
    end

    def assert_refusal(message)
      before = financial_state
      error = assert_raises(Provider::TradeRepublicClient::Error) { refresh_locally }
      assert_match message, error.message
      assert_equal before, financial_state
    end

    def ledger_and_history
      [ @wallet.entries, @wallet.trades, @wallet.holdings.where(date: ...Date.current), @wallet.balances.where(date: ...Date.current) ]
        .map { |scope| scope.order(:id).map(&:attributes) }
    end

    def financial_state
      ledger_and_history + [ @wallet.reload.attributes, @wallet.holdings.order(:id).map(&:attributes), @wallet.balances.order(:id).map(&:attributes),
        @portfolio.reload.position_snapshot, @cash_wallet.reload.attributes, @cash_wallet.entries.order(:id).map(&:attributes),
        @cash_wallet.valuations.order(:id).map(&:attributes), @cash_wallet.balances.order(:id).map(&:attributes) ]
    end
end
