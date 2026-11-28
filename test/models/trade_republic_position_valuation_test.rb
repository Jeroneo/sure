require "test_helper"
require "ostruct"

class TradeRepublicPositionValuationTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    travel_to Time.zone.parse("2026-11-27 19:00:00")
    @item = trade_republic_items(:configured_item)
    @item.trade_republic_accounts.destroy_all
    @account = @item.family.accounts.create!(
      name: "TR Position Valuation", balance: 200, cash_balance: 0,
      currency: "EUR", accountable: Investment.new
    )
    @provider_account = @item.trade_republic_accounts.create!(
      name: "Portfolio", kind: "portfolio", trade_republic_account_id: "valuation-test",
      currency: "EUR", current_balance: 200, cash_balance: 0,
      holdings_snapshot_complete: true, last_positions_sync: Time.current,
      raw_positions_payload: [ { "isin" => "TR-VALUATION-TEST", "name" => "Test ETF", "quantity" => "2", "price" => "100", "price_currency" => "EUR", "price_source" => "ticker", "price_observed_at" => 2.hours.ago.iso8601 } ],
      raw_timeline_payload: []
    )
    @provider_account.ensure_account_provider!(@account)
    @security = Security.create!(ticker: "TR-VALUATION-TEST", name: "Test ETF", offline: true)
    Account::MarketDataImporter.any_instance.stubs(:import_all)
  end

  teardown { travel_back }

  test "portfolio import does not create manual balance valuations" do
    assert_no_difference -> { @account.valuations.count } do
      assert_no_enqueued_jobs only: SyncJob do
        TradeRepublicAccount::Processor.new(@provider_account.reload).process
      end
    end
    assert_equal 1, @account.holdings.where(date: Date.current).count
  end

  test "expired broker login does not freeze position valuation at an old balance anchor" do
    @item.update!(status: :requires_update)
    snapshot(date: Date.yesterday, price: 100)
    @account.set_current_balance(200, date: Date.yesterday, schedule_sync: false)
    @security.prices.create!(date: Date.current, price: 120, currency: "EUR")
    anchors = @account.entries.valuations.order(:id).map(&:attributes)
    history = @account.holdings.where(date: ...Date.current).order(:id).map(&:attributes)
    balances = @account.balances.where(date: ...Date.current).order(:id).map(&:attributes)
    Provider::TradeRepublicClient.any_instance.expects(:sync).never

    run_account_sync

    assert_equal BigDecimal("240"), @account.reload.balance
    assert_equal 0, @account.cash_balance
    today = @account.balances.find_by!(date: Date.current, currency: "EUR")
    assert_equal BigDecimal("240"), today.end_balance
    assert_equal BigDecimal("240"), today.end_non_cash_balance
    assert_equal 0, today.end_cash_balance
    assert_equal anchors, @account.entries.valuations.order(:id).map(&:attributes)
    assert_equal history, @account.holdings.where(date: ...Date.current).order(:id).map(&:attributes)
    assert_equal balances, @account.balances.where(date: ...Date.current).order(:id).map(&:attributes)
    assert_equal BigDecimal("2"), @account.holdings.find_by!(date: Date.current, security: @security).qty
    assert_equal BigDecimal("240"), @account.current_holdings.sum(:amount)
    assert_equal BigDecimal("240"), Holding::CurrentForInvestmentAccounts.new([ @account.id ]).relation.sum(:amount)
  end

  test "same day market price outranks a different broker mark" do
    snapshot(date: Date.current, price: 100)
    @security.prices.create!(date: Date.current, price: 120, currency: "EUR")

    run_account_sync

    assert_equal BigDecimal("240"), @account.reload.balance
    assert_equal BigDecimal("120"), @account.holdings.find_by!(date: Date.current, security: @security).price
  end

  test "historical manual valuation cannot manufacture cash in the positions only portfolio" do
    snapshot(date: Date.current, price: 100)
    @account.set_current_balance(999, date: Date.current, schedule_sync: false)
    before_entries = @account.entries.order(:id).map(&:attributes)

    run_account_sync

    assert_equal BigDecimal("200"), @account.reload.balance
    assert_equal 0, @account.balances.find_by!(date: Date.current, currency: "EUR").end_cash_balance
    assert_equal before_entries, @account.entries.order(:id).map(&:attributes)
  end

  test "family sync values positions while leaving expired broker and cash ledger alone" do
    @item.update!(status: :requires_update)
    cash = @item.trade_republic_accounts.create!(
      name: "Cash", kind: "cash", trade_republic_account_id: "cash:valuation-test",
      currency: "EUR", current_balance: 5, cash_balance: 5
    )
    cash_account = @item.family.accounts.create!(name: "TR Cash", balance: 5, currency: "EUR", accountable: Depository.new)
    cash.ensure_account_provider!(cash_account)
    family_sync = @item.family.syncs.create!

    assert_no_difference -> { @item.syncs.count } do
      assert_no_difference -> { cash_account.syncs.count } do
        Family::Syncer.new(@item.family).perform_sync(family_sync)
      end
    end

    assert @account.syncs.where(parent: family_sync).exists?
  end

  test "family sync does not separately schedule positions when broker sync can do it" do
    @item.update!(status: :good)
    family_sync = @item.family.syncs.create!

    assert_no_difference -> { @account.syncs.count } do
      Family::Syncer.new(@item.family).perform_sync(family_sync)
    end
    assert @item.syncs.where(parent: family_sync).exists?
  end

  test "a complete empty broker snapshot closes positions instead of resurrecting yesterday holdings" do
    snapshot(date: Date.yesterday, price: 100)
    @account.holdings.create!(security: @security, date: Date.current, qty: 2, price: 100, amount: 200, currency: "EUR",
      account_provider: @provider_account.account_provider)
    @provider_account.update!(raw_positions_payload: [], current_balance: 0)
    @security.prices.create!(date: Date.current, price: 120, currency: "EUR")
    TradeRepublicAccount::HoldingsProcessor.new(@provider_account.reload).process

    run_account_sync

    assert_equal 0, @account.reload.balance
    assert_equal 0, @account.holdings.where(date: Date.current).sum(:qty)
    assert_empty @account.current_holdings
    assert_empty Holding::CurrentForInvestmentAccounts.new([ @account.id ]).relation
  end

  test "incomplete snapshot preserves older positions while marking their prices independently" do
    snapshot(date: Date.yesterday, price: 100)
    second = Security.create!(ticker: "TR-VALUATION-SECOND", name: "Second ETF", offline: true)
    @account.holdings.create!(
      security: second, date: Date.current, qty: 3, price: 10, amount: 30, currency: "EUR",
      account_provider: @provider_account.account_provider, external_id: "tr-test-second"
    )
    @provider_account.update!(
      raw_positions_payload: [ { "isin" => second.ticker, "quantity" => "3", "price" => "10", "price_currency" => "EUR", "price_source" => "ticker", "price_observed_at" => 2.hours.ago.iso8601 } ],
      holdings_snapshot_complete: false, last_positions_sync: Time.current
    )
    @security.prices.create!(date: Date.current, price: 120, currency: "EUR")
    second.prices.create!(date: Date.current, price: 20, currency: "EUR")

    TradeRepublicAccount::HoldingsProcessor.new(@provider_account.reload).process
    run_account_sync

    assert_equal BigDecimal("300"), @account.reload.balance
    assert_equal BigDecimal("2"), @account.holdings.find_by!(date: Date.current, security: @security).qty
    assert_equal BigDecimal("20"), @account.holdings.find_by!(date: Date.current, security: second).price
  end

  test "mixed provider and cash accounts retain their ordinary balance model" do
    other_provider = @item.family.ibkr_items.create!(name: "Other", query_id: "test", token: "test")
      .ibkr_accounts.create!(name: "Other", ibkr_account_id: "other-provider", currency: "EUR")
    assert other_provider.ensure_account_provider!(@account)
    assert_not @provider_account.positions_valued?
    @provider_account.update!(kind: :cash)
    assert_not @provider_account.positions_valued?
  end

  test "separate crypto wallet is valued from its positions without mixing portfolio or cash" do
    @item.update!(status: :requires_update)
    Onchain::SecurityResolver.stubs(:price_provider_enabled?).returns(false)
    @security = Security.create!(ticker: "XF000BTC0017", name: "Bitcoin", offline: true)
    @provider_account.update!(raw_positions_payload: [ { "isin" => @security.ticker, "quantity" => "2", "price" => "100", "price_currency" => "EUR", "price_source" => "ticker", "price_observed_at" => 2.hours.ago.iso8601 } ])
    snapshot(date: Date.yesterday, price: 100)
    crypto_account = @item.family.accounts.create!(
      name: "TR Crypto", balance: 200, cash_balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "exchange")
    )
    crypto = @item.trade_republic_accounts.create!(
      name: "Crypto", kind: "crypto", trade_republic_account_id: "crypto:valuation-test", currency: "EUR", current_balance: 200
    )
    crypto.ensure_account_provider!(crypto_account)
    @security.prices.create!(date: Date.current, price: 120, currency: "EUR")
    Provider::TradeRepublicClient.any_instance.expects(:sync).never

    Account::Syncer.new(crypto_account.reload).perform_sync(OpenStruct.new(window_start_date: nil))

    assert_equal BigDecimal("240"), crypto_account.reload.balance
    assert_equal 0, crypto_account.cash_balance
    assert_empty crypto_account.valuations
    assert_equal 0, @account.reload.balance
    assert_empty @account.current_holdings
    assert_equal BigDecimal("240"), Holding::CurrentForInvestmentAccounts.new([ @account.id, crypto_account.id ]).relation.sum(:amount)
  end

  test "a partial snapshot cannot revive a security closed by an earlier complete snapshot" do
    snapshot(date: 2.days.ago.to_date, price: 100)
    @security.prices.create!(date: Date.current, price: 120, currency: "EUR")
    @provider_account.update!(raw_positions_payload: [], last_positions_sync: 1.day.ago, holdings_snapshot_complete: true)
    TradeRepublicAccount::HoldingsProcessor.new(@provider_account.reload).process
    @provider_account.update!(
      raw_positions_payload: [ { "isin" => "TR-PARTIAL-B", "quantity" => "3", "price" => "10", "price_currency" => "EUR", "price_source" => "ticker", "price_observed_at" => 2.hours.ago.iso8601 } ],
      last_positions_sync: Time.current, holdings_snapshot_complete: false
    )
    TradeRepublicAccount::HoldingsProcessor.new(@provider_account.reload).process

    run_account_sync

    assert_equal BigDecimal("30"), @account.reload.balance
    assert_not @account.current_holdings.where(security: @security).exists?
  end

  test "cached positions retain their observation date and replay a later full sale" do
    @provider_account.update!(raw_positions_payload: [ { "isin" => @security.ticker, "quantity" => "2", "price" => "100", "price_currency" => "EUR", "price_source" => "ticker", "price_observed_at" => 1.day.ago.iso8601 } ], last_positions_sync: 1.day.ago)
    snapshot(date: Date.yesterday, price: 100)
    @account.entries.create!(
      date: Date.current, amount: -240, currency: "EUR", name: "Later sale", source: "trade_republic",
      entryable: Trade.new(security: @security, qty: -2, price: 120, currency: "EUR", investment_activity_label: "Sell")
    )
    @security.prices.create!(date: Date.current, price: 120, currency: "EUR")
    TradeRepublicAccount::Processor.new(@provider_account.reload).process

    run_account_sync

    assert_equal 0, @account.reload.balance
    assert_empty @account.current_holdings
    assert_equal 0, @account.holdings.where(date: Date.current).sum(:qty)
  end

  test "missing FX uses an honest EUR fallback instead of relabeling USD" do
    snapshot(date: Date.yesterday, price: 100)
    @security.prices.create!(date: Date.current, price: 120, currency: "USD")
    ExchangeRate.delete_all

    run_account_sync

    assert_equal BigDecimal("200"), @account.reload.balance
    holding = @account.holdings.find_by!(date: Date.current, security: @security)
    assert_equal BigDecimal("100"), holding.price
    assert_equal "EUR", holding.currency
  end

  test "an unpriced position still supplies complete valid membership" do
    snapshot(date: Date.current, price: 100)
    @provider_account.update!(raw_positions_payload: [ { "isin" => "TR-UNPRICED-B", "quantity" => "3", "price" => nil } ])

    TradeRepublicAccount::HoldingsProcessor.new(@provider_account.reload).process

    state = @provider_account.reload.position_snapshot
    assert state["complete_observed_at"]
    row = state.fetch("positions").values.find { |position| position["isin"] == "TR-UNPRICED-B" }
    assert_equal BigDecimal("3"), BigDecimal(row.fetch("qty"))
    assert_nil row["price"]
    assert_equal BigDecimal("2"), @account.holdings.find_by!(date: Date.current, security: @security).qty
  end

  test "valid FX marks foreign quotes in account currency" do
    snapshot(date: Date.yesterday, price: 100)
    @security.prices.create!(date: Date.current, price: 120, currency: "USD")
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current, rate: "0.9")

    run_account_sync

    assert_equal BigDecimal("216"), @account.reload.balance
    assert_equal "EUR", @account.current_holdings.sole.currency
  end

  test "first buy after a complete empty snapshot is replayed from the wallet baseline" do
    @provider_account.update!(raw_positions_payload: [], last_positions_sync: 1.day.ago)
    TradeRepublicAccount::HoldingsProcessor.new(@provider_account.reload).process
    @account.entries.create!(
      date: Date.current, amount: 240, currency: "EUR", name: "First buy", source: "trade_republic",
      entryable: Trade.new(security: @security, qty: 2, price: 120, currency: "EUR", investment_activity_label: "Buy")
    )
    @provider_account.update!(holdings_snapshot_complete: false)
    @security.prices.create!(date: Date.current, price: 120, currency: "EUR")

    run_account_sync

    assert_equal BigDecimal("240"), @account.reload.balance
    assert_equal BigDecimal("2"), @account.current_holdings.sole.qty
    assert @account.holdings.all? { |holding| holding.qty >= 0 }
  end

  test "an unpriced positive position retains the broker observation without modifying publication" do
    snapshot(date: Date.yesterday, price: 100)
    @security.prices.create!(date: Date.current, price: 120, currency: "USD")
    ExchangeRate.delete_all
    @provider_account.update!(
      raw_positions_payload: [ { "isin" => "TR-PARTIAL-B", "quantity" => "3", "price" => nil } ], holdings_snapshot_complete: false
    )
    holdings_before = @account.holdings.order(:id).map(&:attributes)
    state_before = @provider_account.reload.position_snapshot.deep_dup
    entries_before = @account.entries.order(:id).map(&:attributes)
    balances_before = @account.balances.order(:id).map(&:attributes)

    assert_raises Provider::TradeRepublicClient::ProviderUnavailable do
      TradeRepublicAccount::Processor.new(@provider_account.reload).process
    end

    assert_equal BigDecimal("200"), @account.reload.balance
    assert_equal holdings_before, @account.holdings.order(:id).map(&:attributes)
    state = @provider_account.reload.position_snapshot
    assert_equal state_before.slice("published_date", "published_positions", "valuation_status", "complete_observed_at"),
      state.slice("published_date", "published_positions", "valuation_status", "complete_observed_at")
    observed = state.fetch("positions").values.find { |row| row["isin"] == "TR-PARTIAL-B" }
    assert_equal "3.0", observed.fetch("qty")
    assert_nil observed.fetch("price")
    assert_equal entries_before, @account.entries.order(:id).map(&:attributes)
    assert_equal balances_before, @account.balances.order(:id).map(&:attributes)
    assert_equal BigDecimal("200"), @account.current_holdings.sum(:amount)
    assert_equal BigDecimal("200"), Holding::CurrentForInvestmentAccounts.new([ @account.id ]).relation.sum(:amount)
  end

  test "a carried broker price does not outrank a fresh market quote" do
    snapshot(date: Date.yesterday, price: 100)
    @provider_account.update!(raw_positions_payload: [
      { "isin" => @security.ticker, "quantity" => "2", "price" => "100", "price_currency" => "EUR", "price_source" => "ticker", "price_observed_at" => 2.hours.ago.iso8601, "price_carried_forward" => true }
    ], holdings_snapshot_complete: false)
    @security.prices.create!(date: Date.current, price: 120, currency: "EUR")

    TradeRepublicAccount::Processor.new(@provider_account.reload).process
    run_account_sync

    assert_equal BigDecimal("240"), @account.reload.balance
    assert_equal BigDecimal("120"), @account.current_holdings.sole.price
  end

  test "legacy closed membership is bootstrapped before a later partial snapshot" do
    @account.holdings.create!(
      security: @security, date: 2.days.ago.to_date, qty: 2, price: 100, amount: 200, currency: "EUR",
      account_provider: @provider_account.account_provider, external_id: "legacy-a"
    )
    @provider_account.update!(
      raw_positions_payload: [ { "isin" => "TR-LEGACY-B", "quantity" => "3", "price" => "10", "price_currency" => "EUR", "price_source" => "ticker", "price_observed_at" => 1.day.ago.iso8601 } ],
      last_positions_sync: 1.day.ago
    )
    run_account_sync
    assert_equal BigDecimal("30"), @account.reload.balance
    assert_not @account.current_holdings.where(security: @security).exists?

    @provider_account.update!(
      raw_positions_payload: [ { "isin" => "TR-LEGACY-C", "quantity" => "4", "price" => "5", "price_currency" => "EUR", "price_source" => "ticker", "price_observed_at" => 2.hours.ago.iso8601 } ],
      holdings_snapshot_complete: false, last_positions_sync: Time.current
    )
    TradeRepublicAccount::HoldingsProcessor.new(@provider_account.reload).process
    run_account_sync

    assert_equal BigDecimal("50"), @account.reload.balance
    assert_not @account.current_holdings.where(security: @security).exists?
  end

  test "a carried same day broker price does not outrank a fresh market quote" do
    snapshot(date: Date.current, price: 100)
    @provider_account.update!(
      raw_positions_payload: [ { "isin" => @security.ticker, "quantity" => "2", "price" => "100", "price_currency" => "EUR", "price_source" => "ticker", "price_observed_at" => 2.hours.ago.iso8601, "price_carried_forward" => true } ],
      holdings_snapshot_complete: false, last_positions_sync: Date.current.noon + 1.hour
    )
    @security.prices.create!(date: Date.current, price: 120, currency: "EUR")
    TradeRepublicAccount::HoldingsProcessor.new(@provider_account.reload).process

    run_account_sync

    assert_equal BigDecimal("240"), @account.reload.balance
    assert_equal BigDecimal("120"), @account.current_holdings.sole.price
  end

  test "an initial partial snapshot cannot invent legacy complete membership" do
    @account.holdings.create!(
      security: @security, date: Date.yesterday, qty: 2, price: 100, amount: 200, currency: "EUR",
      account_provider: @provider_account.account_provider, external_id: "legacy-unknown"
    )
    @provider_account.update!(holdings_snapshot_complete: false)

    run_account_sync

    assert_equal BigDecimal("200"), @account.reload.balance
    assert_equal BigDecimal("2"), @account.current_holdings.sole.qty
    state = @provider_account.reload.position_snapshot
    assert_nil state["complete_observed_at"]
    assert state["published_partial"]
  end

  test "a timeline only first buy needs broker activity even after a market mark arrives" do
    @provider_account.update!(raw_positions_payload: [], last_positions_sync: Date.current.noon)
    TradeRepublicAccount::HoldingsProcessor.new(@provider_account.reload).process
    @provider_account.update!(holdings_snapshot_complete: false, raw_timeline_payload: [
      {
        "id" => "after-empty", "timestamp" => (Date.current.noon + 1.hour).iso8601, "eventType" => "ORDER_EXECUTED",
        "detail" => { "category" => "orderExecution", "isin" => @security.ticker, "quantity" => "2", "price" => "120", "amount" => "240", "currency" => "EUR" }
      }
    ])

    entries_before = @account.entries.order(:id).map(&:attributes)
    snapshot_before = @provider_account.reload.position_snapshot
    assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { run_account_sync }

    assert_equal entries_before, @account.entries.order(:id).map(&:attributes)
    assert_equal 0, @account.trades.count
    assert_equal 200, @account.reload.balance
    assert_equal 0, @account.current_holdings.sum(:qty)
    assert_equal snapshot_before, @provider_account.reload.position_snapshot

    @security.prices.create!(date: Date.current, price: 115, currency: "EUR")
    assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { run_account_sync }
    assert_equal entries_before, @account.entries.order(:id).map(&:attributes)
    assert_empty @account.trades
    assert_equal 200, @account.reload.balance
    assert_equal 0, @account.current_holdings.sum(:qty)
    assert_equal snapshot_before, @provider_account.reload.position_snapshot

    result = @item.process_accounts.sole
    assert result[:success], result[:error]
    assert_equal 2, @account.trades.sole.qty
    assert_equal 230, @account.reload.balance
    assert_equal 2, @account.current_holdings.sole.qty
  end

  test "importer retains the position observation time rather than the end of timeline collection" do
    observed = Date.current.beginning_of_day + 1.hour
    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(Struct.new(:data).new({
      "account" => { "brokerage_account_id" => "valuation-test", "currency" => "EUR" },
      "positions" => [], "positions_observed_at" => observed.iso8601(6), "events" => []
    }))

    TradeRepublicItem::Importer.new(@item, provider: provider).import

    assert_equal observed, @provider_account.reload.last_positions_sync
  end

  test "closing a position does not require FX for a zero exposure" do
    snapshot(date: Date.yesterday, price: 100)
    @security.prices.create!(date: Date.current, price: 120, currency: "USD")
    ExchangeRate.delete_all
    @provider_account.update!(raw_positions_payload: [], last_positions_sync: Time.current)
    TradeRepublicAccount::HoldingsProcessor.new(@provider_account.reload).process

    run_account_sync

    assert_equal 0, @account.reload.balance
    assert_empty @account.current_holdings
  end

  private
    def snapshot(date:, price:)
      @account.holdings.create!(
        security: @security, date: date, qty: 2, price: price, amount: price * 2, currency: "EUR",
        account_provider: @provider_account.account_provider, external_id: "tr-test-#{date}"
      )
      @provider_account.update!(last_positions_sync: date.noon)
      TradeRepublicAccount::PositionState.new(@provider_account).apply!(
        positions: [ { security_id: @security.id, qty: 2, price: price, currency: "EUR", price_observed_at: date.noon } ],
        observed_at: date.noon, complete: true, payload_digest: @provider_account.position_payload_digest
      )
    end

    def run_account_sync
      Account::Syncer.new(@account.reload).perform_sync(OpenStruct.new(window_start_date: nil))
    end
end
