require "test_helper"

class TradeRepublicItemTest < ActiveSupport::TestCase
  include TradeRepublicSessionTestHelper, ActiveJob::TestHelper

  test "database enforces one account of each kind per item" do
    item = trade_republic_items(:configured_item)

    assert_raises ActiveRecord::RecordNotUnique do
      item.trade_republic_accounts.create!(
        kind: "portfolio",
        name: "Duplicate portfolio",
        currency: "EUR"
      )
    end
  end

  test "database enforces one active connection per family per brokerage account" do
    family = trade_republic_items(:configured_item).family
    family.trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :good, session_blob: "a", brokerage_account_id: "DE1234"
    )

    assert_raises ActiveRecord::RecordNotUnique do
      family.trade_republic_items.create!(
        name: "Trade Republic", currency: "EUR", status: :good, session_blob: "b", brokerage_account_id: "DE1234"
      )
    end
  end

  test "a connection scheduled for deletion does not block reconnecting the same brokerage account" do
    family = trade_republic_items(:configured_item).family
    deleted = family.trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :good, session_blob: "a", brokerage_account_id: "DE1234",
      scheduled_for_deletion: true
    )

    reconnected = family.trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :good, session_blob: "b", brokerage_account_id: "DE1234"
    )

    assert_not_equal deleted.id, reconnected.id
  end

  test "syncable scope requires a stored session" do
    items = TradeRepublicItem.syncable

    assert_includes items, trade_republic_items(:configured_item)
    assert_not_includes items, trade_republic_items(:no_session_item)
  end

  test "syncable scope excludes reauthentication and pending login states" do
    item = trade_republic_items(:configured_item)
    item.update!(status: :requires_update)
    assert_not_includes TradeRepublicItem.syncable, item

    item.update!(status: :good, pending_login_state: "pending")
    assert_not_includes TradeRepublicItem.syncable, item
  end

  test "syncable scope excludes an ended session but keeps one without a known end" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)
    assert_not_includes TradeRepublicItem.syncable, item

    item.update_columns(session_expires_at: nil)
    assert_includes TradeRepublicItem.syncable, item

    item.update_columns(session_expires_at: 1.hour.from_now)
    assert_includes TradeRepublicItem.syncable, item
  end

  test "session_configured? reflects stored session" do
    assert_predicate trade_republic_items(:configured_item), :session_configured?
    assert_not_predicate trade_republic_items(:no_session_item), :session_configured?
  end

  test "credentials_configured? only needs the phone number" do
    assert_predicate trade_republic_items(:no_session_item), :credentials_configured?
  end

  test "a QR-authenticated item may be good without a phone number" do
    item = TradeRepublicItem.new(
      family: families(:dylan_family),
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :good,
      session_blob: "qr-session"
    )

    assert_predicate item, :valid?
    assert_predicate item, :credentials_configured?
  end

  test "PIN is transient and is not a persisted attribute" do
    item = trade_republic_items(:configured_item)

    assert_not_includes TradeRepublicItem.column_names, "pin"
    item.pin = "1234"

    assert_nil item.reload.pin
  end

  test "sync_status_summary counts linked and unlinked accounts" do
    item = trade_republic_items(:configured_item)
    item.trade_republic_accounts.destroy_all

    assert_match(/discovered yet/i, item.sync_status_summary)
    assert_equal 0, item.total_accounts_count

    linked = item.trade_republic_accounts.create!(
      name: "Summary Linked",
      trade_republic_account_id: "DESUMM",
      currency: "EUR"
    )
    item.trade_republic_accounts.create!(
      kind: "cash",
      name: "Summary Unlinked",
      trade_republic_account_id: "DESUMM2",
      currency: "EUR"
    )
    family_account = item.family.accounts.create!(
      name: "Summary Linked Account",
      balance: 0,
      currency: "EUR",
      accountable: Investment.new
    )
    linked.ensure_account_provider!(family_account)
    linked.reload

    assert_match(/1 linked, 1 need setup/i, item.reload.sync_status_summary)
  end

  test "broker import refuses to retarget a linked legacy provider account by kind" do
    item = trade_republic_items(:configured_item)
    provider_account = trade_republic_accounts(:main_account)
    account = item.family.accounts.create!(name: "Linked portfolio", balance: 7, currency: "EUR", accountable: Investment.new)
    provider_account.ensure_account_provider!(account)
    before = [ item.attributes, item.trade_republic_accounts.order(:id).map(&:attributes), provider_account.account_provider.attributes ]
    provider = mock
    provider.expects(:sync).returns(Provider::TradeRepublicClient::Result.new(data: {
      "status" => "ok", "session_txt" => "wrong-session", "account" => { "brokerage_account_id" => "DEUNRELATED" },
      "cash" => { "amount" => "1.00" }, "positions" => [], "events" => []
    }))
    item.stubs(:trade_republic_provider).returns(provider)

    assert_raises(Provider::TradeRepublicClient::Error) { item.import_latest_data }
    assert_equal before, [ item.reload.attributes, item.trade_republic_accounts.order(:id).map(&:attributes), provider_account.reload.account_provider.attributes ]
  end

  [ "DE1234", "DEOTHER" ].each do |brokerage_id|
    test "legacy unlinked import binds retained brokerage identity for #{brokerage_id}" do
      item = trade_republic_items(:configured_item)
      portfolio = trade_republic_accounts(:main_account)
      cached = { "id" => "old-event", "timestamp" => "2026-11-01" }
      incoming = { "id" => "new-event", "timestamp" => "2026-11-02" }
      portfolio.update!(raw_timeline_payload: [ cached ])
      item.update!(brokerage_account_id: nil, newest_event_id: cached["id"],
        timeline_cursors: { "timelineTransactions" => { "backfill_cursor" => "older" } })
      before = [ item.attributes, item.trade_republic_accounts.order(:id).map(&:attributes) ]
      assert_nil portfolio.account_provider
      provider = mock
      provider.expects(:sync).returns(Provider::TradeRepublicClient::Result.new(data: {
        "status" => "ok", "session_txt" => "new-session", "account" => { "brokerage_account_id" => brokerage_id },
        "cash" => { "amount" => "10.00" }, "positions" => [], "events" => [ incoming ],
        "newest_event_id" => incoming["id"], "timeline_cursors" => {}
      }))
      item.stubs(:trade_republic_provider).returns(provider)

      assert_no_difference "AccountProvider.count" do
        if brokerage_id == "DE1234"
          assert item.import_latest_data[:success]
          assert_equal brokerage_id, item.reload.brokerage_account_id
          assert_equal "new-session", item.session_blob
          assert_equal [ cached, incoming ], portfolio.reload.raw_timeline_payload
        else
          assert_raises(TradeRepublicItem::AccountIdentityMismatch) { item.import_latest_data }
          assert_equal before, [ item.reload.attributes, item.trade_republic_accounts.order(:id).map(&:attributes) ]
        end
      end
    end
  end

  test "a named empty unlinked provider row still binds its brokerage identity" do
    item = trade_republic_items(:configured_item)
    item.trade_republic_accounts.destroy_all
    portfolio = item.trade_republic_accounts.create!(kind: "portfolio", trade_republic_account_id: "DE1234", currency: "EUR")
    assert_nil portfolio.account_provider
    assert_empty portfolio.raw_timeline_payload
    assert_empty portfolio.raw_positions_payload
    item.with_lock do
      assert_raises(TradeRepublicItem::AccountIdentityMismatch) { item.check_brokerage_identity!("DEOTHER") }
      item.check_brokerage_identity!("DE1234")
    end
  end

  test "same-brokerage import preserves the linked legacy cash provider ID" do
    item = trade_republic_items(:configured_item)
    cash = trade_republic_accounts(:cash_account)
    account = item.family.accounts.create!(name: "Linked cash", balance: 7, currency: "EUR", accountable: Depository.new)
    cash.ensure_account_provider!(account)
    provider = mock
    provider.expects(:sync).returns(Provider::TradeRepublicClient::Result.new(data: {
      "status" => "ok", "account" => { "brokerage_account_id" => "DE1234" },
      "cash" => { "amount" => "10.00", "currency" => "EUR" }, "positions" => [], "events" => []
    }))
    item.stubs(:trade_republic_provider).returns(provider)

    assert item.import_latest_data[:success]
    assert_equal "CASH-DE1234", cash.reload.trade_republic_account_id
    assert_equal account.id, cash.account_provider.account_id
    assert_equal 10.to_d, cash.cash_balance
  end

  test "data_quality_summary dedupes portfolio and cash timeline events" do
    item = trade_republic_items(:configured_item)
    item.trade_republic_accounts.destroy_all

    shared = {
      "id" => "evt_shared",
      "eventType" => "CARD_TRANSACTION",
      "category" => "POC_CREATED",
      "status" => "EXECUTED"
    }
    cash_only = {
      "id" => "evt_cash_only",
      "eventType" => "PAYMENT_INBOUND",
      "category" => "PAYMENT_RECEIVED"
    }
    admin = {
      "id" => "evt_admin",
      "eventType" => "CARD_VERIFICATION",
      "title" => "Card verification"
    }
    legal_docs = {
      "id" => "evt_legal",
      "title" => "Legal documents",
      "subtitle" => "Accepted"
    }
    order_created = {
      "id" => "evt_order_created",
      "eventType" => "TRADING_ORDER_CREATED",
      "title" => "SanDisk",
      "subtitle" => "Limit buy created"
    }
    mapping_gap = {
      "id" => "evt_gap",
      "eventType" => "BRAND_NEW_MAPPING_GAP",
      "title" => "Mystery"
    }

    item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-DQ-P",
      currency: "EUR",
      raw_timeline_payload: [ shared, admin, legal_docs, order_created, mapping_gap ]
    )
    item.trade_republic_accounts.create!(
      kind: "cash",
      name: "Cash",
      trade_republic_account_id: "DE-DQ-C",
      currency: "EUR",
      raw_timeline_payload: [ shared, cash_only, admin ]
    )

    summary = item.data_quality_summary

    assert_equal 6, summary[:events]
    assert_equal 1, summary[:unknown_events]
  end

  test "process_accounts processes portfolio before cash even when cash was created first" do
    item = trade_republic_items(:configured_item)
    item.trade_republic_accounts.destroy_all

    cash = item.trade_republic_accounts.create!(
      kind: "cash",
      name: "Cash First",
      trade_republic_account_id: "DE-ORD-C",
      currency: "EUR"
    )
    portfolio = item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio Second",
      trade_republic_account_id: "DE-ORD-P",
      currency: "EUR"
    )

    cash_sure = item.family.accounts.create!(
      name: "TR Cash Order",
      balance: 0,
      cash_balance: 0,
      currency: "EUR",
      accountable: Depository.new
    )
    portfolio_sure = item.family.accounts.create!(
      name: "TR Portfolio Order",
      balance: 0,
      cash_balance: 0,
      currency: "EUR",
      accountable: Investment.new
    )
    cash.ensure_account_provider!(cash_sure)
    portfolio.ensure_account_provider!(portfolio_sure)

    processed_kinds = []
    [ portfolio, cash ].each do |provider_account|
      processor = stub(position_group: [])
      processor.expects(:process).with do
        processed_kinds << provider_account.kind
        true
      end.returns(true)
      TradeRepublicAccount::Processor.expects(:new).with(provider_account).returns(processor)
    end

    item.process_accounts

    assert_equal %w[portfolio cash], processed_kinds
  end

  test "gives each connection its own device ID" do
    assert_not_equal trade_republic_items(:configured_item).device_id, trade_republic_items(:requires_update_item).device_id
  end

  test "a new connection logs in with its device ID right away" do
    item = TradeRepublicItem.create!(family: families(:dylan_family), phone_number: "+491700000000")

    assert item.device_id.present?
    Provider::TradeRepublicClient.expects(:new).with(has_entry(device_id: item.device_id))
    item.trade_republic_provider(pin: "1234")
  end

  test "a new session records when it expires and plans a sync before then" do
    item = trade_republic_items(:configured_item)
    expires_at = 23.hours.from_now.change(usec: 0)

    assert_enqueued_with job: TradeRepublicPreExpirySyncJob, at: expires_at - TradeRepublicPreExpirySyncJob::LEAD_TIME do
      item.update!(session_blob: trade_republic_session_blob(expires_at: expires_at))
    end
    assert_equal expires_at, item.reload.session_expires_at
  end

  test "a refreshed session with the same expiry plans no extra sync" do
    item = trade_republic_items(:configured_item)
    expires_at = 23.hours.from_now.change(usec: 0)
    item.update!(session_blob: trade_republic_session_blob(expires_at: expires_at))

    assert_no_enqueued_jobs only: TradeRepublicPreExpirySyncJob do
      item.update!(session_blob: trade_republic_session_blob(expires_at: expires_at).sub("session", "renewed"))
    end
  end

  test "an expired session needs a new login" do
    item = trade_republic_items(:configured_item)
    item.update!(session_blob: trade_republic_session_blob(expires_at: 1.minute.ago))

    assert item.good?
    assert item.session_expired?
    assert item.needs_login?
    assert_not item.ready_for_sync?
  end

  test "clearing the session forgets its expiry" do
    item = trade_republic_items(:configured_item)
    item.update!(session_blob: trade_republic_session_blob(expires_at: 5.hours.from_now))

    item.update!(session_blob: nil, status: :requires_update)

    assert_nil item.reload.session_expires_at
  end
end
