require "test_helper"

class TradeRepublicItemSyncerTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper, TradeRepublicSessionTestHelper

  setup do
    @item = trade_republic_items(:configured_item)
  end

  test "sync without session raises AuthenticationRequired and marks requires_update" do
    item = trade_republic_items(:no_session_item)
    sync = Sync.create!(syncable: item)

    assert_raises(Provider::TradeRepublicClient::AuthenticationRequired) do
      TradeRepublicItem::Syncer.new(item).perform_sync(sync)
    end

    assert item.reload.requires_update?
  end

  test "authentication errors mark the item requires_update" do
    sync = Sync.create!(syncable: @item)
    @item.stubs(:import_latest_data).raises(Provider::TradeRepublicClient::LoginExpired, "login expired")

    assert_raises(Provider::TradeRepublicClient::LoginExpired) do
      TradeRepublicItem::Syncer.new(@item).perform_sync(sync)
    end

    assert @item.reload.requires_update?
    assert_match(/expired/, sync.reload.sync_stats.dig("errors", 0, "message").to_s)
  end

  test "successful sync imports data and collects health stats" do
    brokerage_id = trade_republic_accounts(:main_account).trade_republic_account_id
    sync = Sync.create!(syncable: @item)

    result = client_result(
      "status" => "ok",
      "session_txt" => "# refreshed",
      "account" => { "brokerage_account_id" => brokerage_id, "currency" => "EUR" },
      "cash" => { "amount" => "10.00", "currency" => "EUR" },
      "positions" => [],
      "events" => [],
      "newest_event_id" => nil,
      "warnings" => []
    )

    provider = mock("trade_republic_provider")
    provider.expects(:sync).returns(result)
    Provider::TradeRepublicClient.any_instance.stubs(:sync).returns(result)

    @item.stubs(:trade_republic_provider).returns(provider)

    TradeRepublicItem::Syncer.new(@item).perform_sync(sync)

    assert_not_nil @item.trade_republic_accounts.find_by(trade_republic_account_id: brokerage_id)
    assert_equal brokerage_id, @item.reload.brokerage_account_id
  end

  test "sync schedules one account sync per account under the item sync" do
    family = @item.family
    accounts = {
      trade_republic_accounts(:main_account) => family.accounts.create!(
        name: "TR Portfolio", balance: 0, currency: "EUR", accountable: Investment.new
      ),
      trade_republic_accounts(:cash_account) => family.accounts.create!(
        name: "TR Cash", balance: 0, currency: "EUR", accountable: Depository.new
      )
    }
    accounts.each { |provider_account, account| provider_account.ensure_account_provider!(account) }
    # The stubbed import leaves a complete observation of an empty portfolio.
    trade_republic_accounts(:main_account).update!(
      raw_positions_payload: [], holdings_snapshot_complete: true, last_positions_sync: Time.current, current_balance: 0
    )
    @item.stubs(:import_latest_data).returns({})
    sync = Sync.create!(syncable: @item)

    assert_enqueued_jobs 2, only: SyncJob do
      TradeRepublicItem::Syncer.new(@item).perform_sync(sync)
    end

    accounts.each do |provider_account, account|
      assert_equal [ sync.id ], account.syncs.pluck(:parent_id)
      if provider_account.cash?
        assert account.reload.has_current_anchor?
        assert_equal provider_account.account_balance.to_d, account.current_anchor_balance.to_d
      else
        assert_not account.reload.has_current_anchor?
        assert_empty account.valuations
      end
    end
  end

  test "records the pending timeline backfills" do
    @item.stubs(:import_latest_data).returns({ detail_backfill_count: 0, timeline_backfill_count: 2 })
    sync = Sync.create!(syncable: @item)

    TradeRepublicItem::Syncer.new(@item).perform_sync(sync)

    assert_equal 2, sync.reload.sync_stats["tr_timeline_backfills"]
  end

  [ :success, :unauthorized, :expired ].each do |outcome|
    test "late broker #{outcome} cannot overwrite a same-brokerage replacement" do
      session_a = trade_republic_session_blob(expires_at: 10.minutes.from_now)
      session_b = trade_republic_session_blob(expires_at: 20.minutes.from_now)
      @item.update!(session_blob: session_a, brokerage_account_id: "DE1234")
      before = nil
      item_id = @item.id
      provider = Object.new
      provider.define_singleton_method(:sync) do |session_txt:, **|
        raise "unexpected session" unless session_txt == session_a
        successor = TradeRepublicItem.find(item_id)
        successor.with_lock do
          successor.update!(session_blob: session_b, status: :good, newest_event_id: "successor-cursor",
            timeline_cursors: { "timeline" => { "newest_event_id" => "successor-cursor" } }, pending_login_state: "successor-challenge")
          successor.trade_republic_accounts.find_by!(kind: "portfolio").update!(raw_timeline_payload: [ { "id" => "successor-event" } ])
        end
        before = [ successor.reload.attributes, successor.trade_republic_accounts.order(:id).map(&:attributes) ]
        if outcome == :unauthorized
          raise Provider::TradeRepublicClient::AuthenticationRequired, "Unauthorized (401)"
        end
        Provider::TradeRepublicClient::Result.new(data: outcome == :expired ? { "status" => "session_expired" } : {
          "status" => "ok", "session_txt" => "old-refresh", "account" => { "brokerage_account_id" => "DE1234" },
          "positions" => [], "cash" => { "amount" => "1.00" }, "events" => [ { "id" => "old-event" } ], "newest_event_id" => "old-cursor"
        })
      end
      @item.stubs(:trade_republic_provider).returns(provider)

      sync = Sync.create!(syncable: @item)
      sync.perform

      assert_not_nil before
      assert_equal before, [ @item.reload.attributes, @item.trade_republic_accounts.order(:id).map(&:attributes) ]
      assert sync.reload.failed?, "superseded evidence must not count as a broker success"
    end
  end

  test "current broker 401 still requires reconnect" do
    @item.update!(session_blob: trade_republic_session_blob(expires_at: 10.minutes.from_now))
    request = stub_request(:get, "https://api.traderepublic.com/api/v1/auth/web/session").to_return(status: 401)
    sync = Sync.create!(syncable: @item)
    sync.perform

    assert @item.reload.requires_update?
    assert sync.reload.failed?
    assert_equal "auth_error", sync.sync_stats.dig("errors", 0, "category")
    assert_requested request
  end

  test "current broker success advances the completed timestamp" do
    @item.stubs(:trade_republic_provider).returns(stub(sync: client_result({
      "status" => "ok", "account" => { "brokerage_account_id" => "DE1234", "currency" => "EUR" },
      "cash" => { "amount" => "10.00", "currency" => "EUR" }, "positions" => [], "events" => []
    })))
    assert_nil @item.last_synced_at
    sync = Sync.create!(syncable: @item)
    sync.perform

    assert sync.reload.completed?
    assert_equal sync.completed_at, @item.reload.last_synced_at
    assert_equal sync.id, Sync.latest_completed_by_syncable([ @item ]).fetch([ "TradeRepublicItem", @item.id ]).id
  end

  test "expiry after enqueue skips the broker and queues only the local position refresh" do
    prior = Sync.create!(syncable: @item)
    prior.start!
    prior.complete!
    assert_equal prior.reload.completed_at, @item.last_synced_at
    @item.update!(session_blob: trade_republic_session_blob(expires_at: 5.minutes.from_now))
    portfolio = @item.family.accounts.create!(name: "TR Portfolio", balance: 0, currency: "EUR", accountable: Investment.new)
    cash = @item.family.accounts.create!(name: "TR Cash", balance: 0, currency: "EUR", accountable: Depository.new)
    provider = trade_republic_accounts(:main_account)
    provider.ensure_account_provider!(portfolio)
    trade_republic_accounts(:cash_account).ensure_account_provider!(cash)
    security = Security.create!(ticker: "XF000BTC0017", name: "Test holding", offline: true)
    portfolio.holdings.create!(security: security, date: Date.yesterday, qty: 2, price: 10, amount: 20,
      currency: "EUR", account_provider: provider.account_provider, external_id: "legacy-expiry-holding")
    security.prices.create!(date: Date.current, price: 12, currency: "EUR")
    sync = @item.sync_later
    assert_enqueued_with(job: SyncJob, args: [ sync ])
    assert @item.ready_for_sync?

    travel 6.minutes do
      perform_enqueued_jobs(only: SyncJob)

      assert @item.reload.needs_login?
      assert_nil sync.reload.error
      assert_equal "requires_reconnect", sync.sync_stats["tr_broker_sync_status"]
      assert_equal true, sync.sync_stats["tr_broker_sync_skipped"]
      assert_equal [ portfolio.id ], sync.children.where(syncable_type: "Account").pluck(:syncable_id)
      perform_enqueued_jobs(only: SyncJob)
      assert sync.reload.completed?
      assert_equal prior.completed_at, @item.last_synced_at
      assert_equal prior.id, Sync.latest_completed_by_syncable([ @item ]).fetch([ "TradeRepublicItem", @item.id ]).id
      assert_equal prior.completed_at, @item.reload.tap { |item| item.syncs.load }.last_synced_at
      child = sync.children.first
      child.update!(sync_stats: { "tr_broker_sync_skipped" => true })
      assert_equal child.completed_at, portfolio.reload.last_synced_at
      assert_equal child.id, Sync.latest_completed_by_syncable([ portfolio ]).fetch([ "Account", portfolio.id ]).id
      assert_equal BigDecimal("24"), portfolio.reload.balance
      assert_not_requested :get, "https://api.traderepublic.com/api/v1/auth/web/session"
      assert_not_requested :get, "https://api.traderepublic.com/api/v2/auth/account"
    end
  end

  private

    def client_result(data)
      Provider::TradeRepublicClient::Result.new(data: data)
    end
end

class TradeRepublicCommittedGenerationTest < ActiveSupport::TestCase
  include TradeRepublicSessionTestHelper

  self.use_transactional_tests = false

  teardown { @committed_item&.destroy! }

  [ :success, :http_401 ].each do |outcome|
    test "committed reauthentication survives an in-flight broker #{outcome}" do
      a = trade_republic_session_blob(expires_at: 10.minutes.from_now)
      b = trade_republic_session_blob(expires_at: 20.minutes.from_now)
      @committed_item = families(:dylan_family).trade_republic_items.create!(
        name: "Committed generation test", currency: "EUR", session_blob: a, brokerage_account_id: "DE-COMMIT"
      )
      expected = nil
      reconnect = lambda do
        TradeRepublicItem.with_connection do |connection|
          refute connection.transaction_open?, "broker I/O held a database transaction"
        end
        successor = TradeRepublicItem.find(@committed_item.id)
        successor.with_lock do
          successor.update!(session_blob: b, newest_event_id: "committed-cursor", pending_login_state: "committed-challenge")
        end
        TradeRepublicItem.with_connection { |connection| refute connection.transaction_open? }
        expected = successor.reload.attributes
      end

      if outcome == :http_401
        stub_request(:get, "https://api.traderepublic.com/api/v1/auth/web/session").to_return do
          reconnect.call
          { status: 401 }
        end
      else
        provider = Object.new
        provider.define_singleton_method(:sync) do |session_txt:, **|
          raise "unexpected session" unless session_txt == a
          reconnect.call
          Provider::TradeRepublicClient::Result.new(data: {
            "status" => "ok", "session_txt" => "old-refresh", "account" => { "brokerage_account_id" => "DE-COMMIT" },
            "positions" => [], "events" => [], "cash" => { "amount" => "1.00" }
          })
        end
        @committed_item.stubs(:trade_republic_provider).returns(provider)
      end

      sync = @committed_item.syncs.create!
      sync.perform

      assert_not_nil expected, sync.reload.error
      assert_equal expected, @committed_item.reload.attributes
      assert_empty @committed_item.trade_republic_accounts
      assert sync.reload.failed?
    end
  end
end
