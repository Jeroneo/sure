require "test_helper"

class ProviderUnlinkBulkLockOrderTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @workers = []
    @family = Family.create!(name: "Bulk unlink lock order", currency: "EUR")
    @wallet = new_wallet("Portfolio wallet")
    @item = @family.trade_republic_items.create!(name: "Bulk unlink", phone_number: "+491****7890")
    @security = Security.create!(ticker: "BULK-UNLINK-LOCK-ORDER", offline: true)
    observed = Time.current.iso8601
    @provider = @item.trade_republic_accounts.create!(name: "Portfolio", currency: "EUR", kind: :portfolio,
      position_snapshot: { "version" => 1, "complete_observed_at" => observed, "all_positions_observed_at" => observed,
        "positions" => { @security.id => { "qty" => "2", "observed_at" => observed, "price" => "40",
          "currency" => "EUR", "price_observed_at" => observed } } })
    @link = AccountProvider.create!(account: @wallet, provider: @provider)
    @holding = @wallet.holdings.create!(security: @security, provider_security_id: @security.id, security_locked: true,
      external_id: "bulk-unlink-protected", date: Date.current, currency: "EUR", qty: 2, price: 30, amount: 60,
      account_provider: @link, cost_basis: 10, cost_basis_source: "manual", cost_basis_locked: true)
    @entry = @wallet.entries.create!(name: "Retained", date: Date.yesterday, amount: 60, currency: "EUR", entryable: Valuation.new)
    @balance = @wallet.balances.create!(date: Date.yesterday, currency: "EUR", balance: 60, cash_balance: 0)
  end

  teardown do
    @workers.each { |worker| worker.kill.join if worker.alive? }
    @item&.destroy!
    DebugLogEntry.where(family: @family).delete_all if @family
    @family&.destroy!
    @security&.destroy!
  end

  test "bulk unlink detaches holdings without changing protected financial records" do
    before = financial_state
    assert_equal [ expected_result ], @item.unlink_all!
    assert_detached
    assert_equal before, financial_state
    assert_equal [ expected_result.merge(provider_link_ids: []) ], @item.unlink_all!
  end

  test "bulk dry run previews captured IDs without writes or row locks" do
    before = financial_state
    sql = capture_sql_queries do
      assert_equal [ expected_result ], @item.unlink_all!(dry_run: true)
    end
    assert_empty sql.grep(/\b(?:INSERT|UPDATE|DELETE|LOCK)\b/i)
    assert_equal @link.attributes, @link.reload.attributes
    assert_equal @link.id, @holding.reload.account_provider_id
    assert_equal({ "name" => true }, @wallet.reload.locked_attributes)
    assert_equal before, financial_state
  end

  test "bulk unlink refuses a captured link rerouted during its account wait and continues" do
    destination = new_wallet("Rerouted wallet")
    other_provider = @item.trade_republic_accounts.create!(id: "ffffffff-ffff-4fff-bfff-ffffffffffff",
      name: "Cash", currency: "EUR", kind: :cash)
    other_link = AccountProvider.create!(account: new_wallet("Cash wallet"), provider: other_provider)
    before = financial_state
    worker = nil
    @wallet.with_lock do
      worker, pid = on_other_connection { @item.unlink_all! }
      assert_match(/SELECT.*"accounts".*FOR UPDATE/, blocking_query(pid, backend_pid, worker).to_s)
      @link.update!(account: destination)
    end

    stale, success = finish(worker)
    assert_equal expected_result, stale.except(:error)
    assert_match(/links changed/, stale.fetch(:error))
    assert_equal({ provider_account_id: other_provider.id, name: other_provider.name, provider_link_ids: [ other_link.id ] }, success)
    assert_not AccountProvider.exists?(other_link.id)
    assert_equal destination.id, @link.reload.account_id
    assert_equal @link.id, @holding.reload.account_provider_id
    assert_equal before, financial_state
    assert_equal 1, DebugLogEntry.where(family: @family, level: "error", provider_key: "trade_republic").count
  end

  test "bulk unlink refuses a replacement link installed after the snapshot" do
    captured = Queue.new
    release = Queue.new
    worker = nil
    observer = lambda do |*, payload|
      next unless Thread.current[:bulk_unlink_snapshot] && payload[:sql].match?(/SELECT .* FROM "account_providers" WHERE/)
      Thread.current[:bulk_unlink_snapshot] = false
      captured << true
      raise "bulk snapshot was not released" unless release.pop(timeout: 10)
    end

    replacement = ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      worker, = on_other_connection do
        Thread.current[:bulk_unlink_snapshot] = true
        @item.unlink_all!
      end
      assert captured.pop(timeout: 5), "bulk unlink did not read the provider links"
      @link.destroy!
      AccountProvider.create!(account: @wallet, provider: @provider).tap do |link|
        @holding.update!(account_provider: link)
      end
    ensure
      release << true
    end
    result, = finish(worker)
    assert_equal expected_result, result.except(:error)
    assert_match(/links changed/, result.fetch(:error))
    assert_equal @wallet.id, replacement.reload.account_id
    assert_equal replacement.id, @holding.reload.account_provider_id
  end

  test "publication wins without a bulk unlink holding lock or a deadlock" do
    worker = cycle_observer = wait = probe = nil
    holder_pid = backend_pid
    deadlocks = observe_deadlocks do
      begin
        publish do
          worker, pid = on_other_connection { @item.unlink_all! }
          wait = blocking_query(pid, holder_pid, worker)
          probe = holding_lock_probe
          trace("publisher=#{holder_pid} unlink=#{pid} unlink_wait=#{wait.inspect} holding_NOWAIT=#{probe}")
          # Only the unfixed path needs a third, read-only connection to
          # observe the reciprocal edge while both writers are blocked.
          if probe != "available"
            cycle_observer, = on_other_connection { reciprocal_blockers(holder_pid, pid) }
          end
        end
      rescue ActiveRecord::Deadlocked => error
        trace("publisher raised #{error.class} SQLSTATE=#{sqlstate(error)}")
      end
      @unlink_results = finish(worker)
    end
    trace("reciprocal pg_blocking_pids=#{finish(cycle_observer).inspect}; deadlocks=#{deadlocks.inspect}; unlink_error=#{@unlink_results.first[:error].to_s.lines.first&.strip.inspect}")
    assert_equal [ "available", [] ], [ probe, deadlocks ], "bulk unlink wrote holdings before acquiring the account"
    assert_match(/SELECT.*"accounts".*FOR UPDATE/, wait.to_s)
    assert_equal [ expected_result ], @unlink_results
    assert_detached
    assert_equal 80, @holding.reload.amount
    assert_equal 80, @wallet.reload.balance
    assert_equal 80, @wallet.balances.find_by!(date: Date.current).end_non_cash_balance
  end

  test "bulk unlink wins and the blocked publisher refuses the detached route" do
    before = financial_state
    worker = nil
    deadlocks = observe_deadlocks do
      Account.transaction do
        assert_equal [ expected_result ], @item.unlink_all!
        worker, pid = on_other_connection do
          publish
        rescue Provider::TradeRepublicClient::ProviderUnavailable => error
          error
        end
        wait = blocking_query(pid, backend_pid, worker)
        trace("unlink=#{backend_pid} publisher=#{pid} publisher_wait=#{wait.inspect}")
        assert_match(/SELECT.*"accounts".*FOR UPDATE/, wait.to_s)
      end
      error = finish(worker)
      assert_instance_of Provider::TradeRepublicClient::ProviderUnavailable, error
      assert_equal TradeRepublicAccount::BalanceMaterializer::Route::ERROR, error.message
    end
    assert_empty deadlocks
    assert_detached
    assert_equal before, financial_state
    assert_not @wallet.balances.exists?(date: Date.current)
  end

  private
    def new_wallet(name)
      @family.accounts.create!(name: name, currency: "EUR", balance: 60, accountable: Investment.new,
        locked_attributes: { "name" => true })
    end

    def expected_result
      { provider_account_id: @provider.id, name: @provider.name, provider_link_ids: [ @link.id ] }
    end

    def financial_state
      [ @wallet.reload.attributes.except("locked_attributes"), @holding.reload.attributes.except("account_provider_id"),
        @entry.reload.attributes, @balance.reload.attributes, @provider.reload.attributes ]
    end

    def assert_detached
      assert TradeRepublicAccount.exists?(@provider.id)
      assert_not AccountProvider.exists?(@link.id)
      assert_nil @holding.reload.account_provider_id
      locks = @wallet.reload.locked_attributes
      assert_equal true, locks["name"]
      assert_equal [ @holding.id ], locks[AccountProvider::DETACHED_TRADE_REPUBLIC_HOLDING_IDS]
    end

    def publish(&block)
      TradeRepublicAccount::BalanceMaterializer.new(Account.find(@wallet.id)).materialize_balances(&block)
    end

    def backend_pid(connection = Account.lease_connection)
      connection.select_value("SELECT pg_backend_pid()")
    end

    def on_other_connection(&operation)
      ready = Queue.new
      caller_pid = backend_pid
      worker = Thread.new do
        Account.connection_pool.with_connection do |connection|
          connection.execute("SET statement_timeout = '15s'")
          ready << backend_pid(connection)
          operation.call
        ensure
          connection.execute("RESET statement_timeout")
        end
      end
      @workers << worker
      pid = ready.pop(timeout: 5)
      assert pid, "second PostgreSQL connection did not start"
      assert_not_equal caller_pid, pid
      [ worker, pid ]
    end

    def finish(worker)
      return unless worker
      assert worker.join(20), "PostgreSQL worker did not finish"
      worker.value
    end

    def blocking_query(waiter, blocker, worker)
      connection = Account.lease_connection
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      loop do
        query = connection.uncached do
          connection.execute("SELECT pg_stat_clear_snapshot()")
          connection.select_value(<<~SQL)
            SELECT query FROM pg_stat_activity WHERE pid = #{Integer(waiter)}
            AND #{Integer(blocker)} = ANY(pg_blocking_pids(pid))
          SQL
        end
        return query if query
        return if worker.join(0.01)
        flunk "no PostgreSQL blocker from #{blocker} to #{waiter}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      end
    end

    def reciprocal_blockers(publisher, unlinker)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
      connection = Account.lease_connection
      loop do
        blockers = connection.uncached do
          connection.select_rows("SELECT pid, pg_blocking_pids(pid)::text FROM unnest(ARRAY[#{Integer(publisher)}, #{Integer(unlinker)}]) AS p(pid)").to_h
        end
        return blockers if blockers == { publisher => "{#{unlinker}}", unlinker => "{#{publisher}}" }
        return if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.01
      end
    end

    def holding_lock_probe
      Holding.transaction(requires_new: true) { Holding.lock("FOR UPDATE NOWAIT").find(@holding.id) }
      "available"
    rescue ActiveRecord::LockWaitTimeout => error
      sqlstate(error)
    end

    def observe_deadlocks
      errors = Queue.new
      observer = lambda do |*, payload|
        error = payload[:exception_object]
        errors << [ payload[:sql], sqlstate(error) ] if error.is_a?(ActiveRecord::Deadlocked)
      end
      ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { yield }
      errors.size.times.map { errors.pop }
    end

    def sqlstate(error)
      error.cause.result.error_field(PG::Result::PG_DIAG_SQLSTATE)
    end

    def trace(message)
      warn message if ENV["TRACE_UNLINK_LOCKS"] == "1"
    end
end
