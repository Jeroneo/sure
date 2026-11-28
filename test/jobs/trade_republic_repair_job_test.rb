require "test_helper"

class TradeRepublicRepairJobTest < ActiveJob::TestCase
  test "skips provider accounts linked to a disabled account" do
    item = trade_republic_items(:configured_item)
    item.trade_republic_accounts.destroy_all
    provider_account = item.trade_republic_accounts.create!(
      name: "Trade Republic Crypto", kind: "crypto", trade_republic_account_id: "crypto:DE1", currency: "EUR"
    )
    account = item.family.accounts.create!(
      name: "Trade Republic Crypto", balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "exchange")
    )
    provider_account.ensure_account_provider!(account)
    account.disable!

    TradeRepublicAccount::Processor.expects(:new).never

    assert_no_difference "Sync.count" do
      TradeRepublicRepairJob.perform_now(item)
    end
  end

  test "repair schedules one local valuation for a positions account without a broker sync" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)
    provider_account = trade_republic_accounts(:main_account)
    account = item.family.accounts.create!(name: "Brokerage", balance: 0, currency: "EUR", accountable: Investment.new)
    provider_account.ensure_account_provider!(account)

    assert_difference "Sync.count", 1 do
      TradeRepublicRepairJob.perform_now(item)
    end
    assert_equal 1, account.syncs.count
    assert_equal 0, item.syncs.count
  end

  test "repair on a ready connection queues only position valuation and preserves edited activity and cash" do
    item = trade_republic_items(:configured_item)
    portfolio = trade_republic_accounts(:main_account)
    cash_provider = trade_republic_accounts(:cash_account)
    cash_provider.update!(raw_timeline_payload: [ {
      "id" => "offline-deposit", "timestamp" => 1.day.ago.iso8601,
      "type" => "INCOMING_TRANSFER", "amount" => { "value" => 20, "currency" => "EUR" }
    } ])
    investment = item.family.accounts.create!(name: "Brokerage", balance: 50, currency: "EUR", accountable: Investment.new)
    cash = item.family.accounts.create!(name: "Cash", balance: 100, cash_balance: 100, currency: "EUR", accountable: Depository.new)
    portfolio.ensure_account_provider!(investment)
    cash_provider.ensure_account_provider!(cash)
    entry = cash.entries.create!(name: "Edited by user", date: Date.current, amount: -11, currency: "EUR",
      entryable: Transaction.new, external_id: "trade_republic_event_offline-deposit", source: "trade_republic")
    before = [ entry.attributes, entry.entryable.attributes, cash.reload.attributes ]

    TradeRepublicAccount::Processor.expects(:new).never
    TradeRepublicAccount::ActivitiesProcessor.expects(:new).never
    TradeRepublicItem.any_instance.expects(:import_latest_data).never
    Family.any_instance.expects(:auto_match_transfers!).never

    assert_difference "Sync.count", 1 do
      assert_no_difference [ "Entry.count", "Transaction.count", "Trade.count", "Transfer.count", "Valuation.count" ] do
        TradeRepublicRepairJob.perform_now(item)
      end
    end
    assert_equal before, [ entry.reload.attributes, entry.entryable.attributes, cash.reload.attributes ]
    assert_equal 1, investment.syncs.count
    assert_empty cash.syncs
    assert_empty item.syncs
  end

  test "repair reuses an existing local sync" do
    item = trade_republic_items(:configured_item)
    provider_account = trade_republic_accounts(:main_account)
    account = item.family.accounts.create!(name: "Brokerage", balance: 0, currency: "EUR", accountable: Investment.new)
    provider_account.ensure_account_provider!(account)
    account.sync_later

    assert_no_difference "Sync.count" do
      TradeRepublicRepairJob.perform_now(item)
    end
    assert_equal 1, account.syncs.count
  end
end
