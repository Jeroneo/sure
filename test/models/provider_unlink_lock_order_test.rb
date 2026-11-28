require "test_helper"

class ProviderUnlinkLockOrderTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @wallet = @family.accounts.create!(name: "Unlink lock order", currency: "EUR", balance: 60, accountable: Investment.new)
    @item = @family.trade_republic_items.create!(name: "Unlink lock order", phone_number: "+491****7890")
    @security = Security.create!(ticker: "UNLINK-LOCK-ORDER", offline: true)
    observed = Time.current.iso8601
    @provider = @item.trade_republic_accounts.create!(name: "Portfolio", currency: "EUR", kind: :portfolio,
      position_snapshot: { "version" => 1, "complete_observed_at" => observed, "all_positions_observed_at" => observed,
        "positions" => { @security.id => { "qty" => "2", "observed_at" => observed, "price" => "40",
          "currency" => "EUR", "price_observed_at" => observed } } })
    @link = AccountProvider.create!(account: @wallet, provider: @provider)
    @holding = @wallet.holdings.create!(security: @security, date: Date.current, currency: "EUR", qty: 2, price: 30,
      amount: 60, account_provider: @link, cost_basis: 10, cost_basis_locked: true)
  end

  teardown do
    @wallet&.destroy! if @wallet&.persisted? && Account.exists?(@wallet.id)
    @item&.destroy!
    @simplefin_item&.destroy!
    @security&.destroy!
  end

  test "ordinary unlink waits on the publication account without locking its holding" do
    # A populated legacy FK makes the original unlink issue an accounts UPDATE.
    # This is a mixed wallet, so its ordinary publication is the generic one.
    @simplefin_item = @family.simplefin_items.create!(name: "Legacy unlink", access_url: "https://example.test/access")
    legacy = @simplefin_item.simplefin_accounts.create!(name: "Legacy", account_id: "unlink-lock-order", currency: "EUR",
      account_type: "investment", current_balance: 60)
    @wallet.update!(simplefin_account: legacy)
    entry = @wallet.entries.create!(name: "Retained", date: Date.yesterday, amount: 60, currency: "EUR", entryable: Valuation.new)
    balance = @wallet.balances.create!(date: Date.yesterday, currency: "EUR", balance: 60, cash_balance: 0)
    before = [ entry.attributes, balance.attributes, @holding.attributes.except("account_provider_id") ]
    sign_in @user
    errors = Queue.new
    subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      error = payload[:exception_object]
      errors << [ payload[:sql], sqlstate(error) ] if error.is_a?(ActiveRecord::Deadlocked)
    end

    worker = probe = nil
    begin
      @wallet.with_lock do
        worker, pid = on_other_connection { delete unlink_account_path(@wallet) }
        wait = lock_wait(pid, worker)
        probe = holding_lock_probe
        trace("controller account wait=#{wait.inspect}; holding NOWAIT=#{probe}")
        assert_match(/"accounts"/, wait)
        Holding.lock.find(@holding.id)
      end
    rescue ActiveRecord::Deadlocked => error
      trace("publisher exception=#{error.class} SQLSTATE=#{sqlstate(error)}")
    ensure
      finish(worker)
      ActiveSupport::Notifications.unsubscribe(subscription)
    end

    deadlocks = errors.size.times.map { errors.pop }
    trace("controller cycle errors=#{deadlocks.inspect}; unlink status=#{response&.status}; notice=#{flash[:notice].inspect}")
    assert_equal [ "available", [] ], [ probe, deadlocks ], "unlink took the holding before the account publication lock"
    assert_redirected_to accounts_path
    assert_equal I18n.t("accounts.unlink.success"), flash[:notice]
    assert_not @wallet.reload.linked?
    assert_not SimplefinAccount.exists?(legacy.id)
    assert TradeRepublicAccount.exists?(@provider.id)
    assert_not AccountProvider.exists?(@link.id)
    assert_nil @holding.reload.account_provider_id
    assert_equal before, [ entry.reload.attributes, balance.reload.attributes, @holding.attributes.except("account_provider_id") ]
  end

  test "destroy through the Trade Republic provider waits before dependent nullify" do
    before = @holding.attributes.except("account_provider_id", "updated_at", "price", "amount")
    publisher = TradeRepublicAccount::BalanceMaterializer.new(@wallet)
    worker = wait = probe = publication_error = nil
    begin
      publisher.materialize_balances do
        worker, pid = on_other_connection do
          TradeRepublicAccount.find(@provider.id).destroy!
          nil
        rescue ActiveRecord::Deadlocked => error
          error
        end
        wait = lock_wait(pid, worker)
        probe = holding_lock_probe
        trace("provider destroy wait=#{wait.inspect}; holding NOWAIT=#{probe}")
      end
    rescue ActiveRecord::Deadlocked => error
      publication_error = error
    ensure
      destroy_error = finish(worker)
    end

    deadlocks = [ publication_error, destroy_error ].compact.map { |error| sqlstate(error) }
    trace("provider destroy cycle SQLSTATEs=#{deadlocks.inspect}")
    assert_match(/SELECT.*"accounts".*FOR UPDATE/, wait.to_s, "provider destroy bypassed the publication fence (#{probe}, #{deadlocks.inspect})")
    assert_equal [ "available", [] ], [ probe, deadlocks ]
    assert_not TradeRepublicAccount.exists?(@provider.id)
    assert_not AccountProvider.exists?(@link.id)
    assert_nil @holding.reload.account_provider_id
    assert_equal before, @holding.attributes.except("account_provider_id", "updated_at", "price", "amount")
    assert_equal 80, @holding.amount
    assert_equal 80, @wallet.reload.balance
    assert_equal 80, @wallet.balances.find_by!(date: Date.current).end_non_cash_balance
    assert_nil TradeRepublicAccount::BalanceMaterializer.new(@wallet.reload).materialize_balances
  end

  test "publication waiting behind ordinary unlink refuses changed routing without a financial write" do
    sign_in @user
    before = [ @wallet.balance, @holding.attributes.except("account_provider_id"), @provider.position_snapshot ]
    worker = nil
    @wallet.with_lock do
      worker, pid = on_other_connection do
        TradeRepublicAccount::BalanceMaterializer.new(Account.find(@wallet.id)).materialize_balances
      rescue Provider::TradeRepublicClient::ProviderUnavailable => error
        error
      end
      assert_match(/SELECT.*"accounts".*FOR UPDATE/, lock_wait(pid, worker))
      # The outer transaction belongs to the test; the request itself is unchanged.
      delete unlink_account_path(@wallet)
      assert_redirected_to accounts_path
      assert_equal I18n.t("accounts.unlink.success"), flash[:notice]
    end
    error = finish(worker)
    assert_instance_of Provider::TradeRepublicClient::ProviderUnavailable, error
    assert_equal TradeRepublicAccount::BalanceMaterializer::Route::ERROR, error.message
    assert TradeRepublicAccount.exists?(@provider.id)
    assert_not AccountProvider.exists?(@link.id)
    assert_nil @holding.reload.account_provider_id
    assert_equal before, [ @wallet.reload.balance, @holding.attributes.except("account_provider_id"), @provider.reload.position_snapshot ]
    assert_empty @wallet.balances
  ensure
    finish(worker)
  end

  test "publication reports a missing account if the locked record is destroyed before it can publish" do
    worker = nil
    @wallet.with_lock do
      worker, pid = on_other_connection do
        TradeRepublicAccount::BalanceMaterializer.new(Account.find(@wallet.id)).materialize_balances
      rescue Provider::TradeRepublicClient::ProviderUnavailable => error
        error
      end
      assert_match(/SELECT.*"accounts".*FOR UPDATE/, lock_wait(pid, worker))
      @wallet.destroy!
    end
    error = finish(worker)
    # The shared route fence translates a vanished member into the same typed
    # refusal as a replaced link, before any financial publication.
    assert_instance_of Provider::TradeRepublicClient::ProviderUnavailable, error
    assert_equal TradeRepublicAccount::BalanceMaterializer::Route::ERROR, error.message
    assert_not Account.exists?(@wallet.id)
    assert_not Holding.exists?(@holding.id)
    assert_not Balance.exists?(account_id: @wallet.id)
  ensure
    finish(worker)
  end

  private
    def holding_lock_probe
      # Probe the row independently while C2 waits; a savepoint lets C1
      # continue to the real blocking acquisition if the probe refuses.
      Holding.transaction(requires_new: true) { Holding.lock("FOR UPDATE NOWAIT").find(@holding.id) }
      "available"
    rescue ActiveRecord::LockWaitTimeout => error
      sqlstate(error)
    end

    def on_other_connection(&operation)
      publisher_pid = Account.lease_connection.select_value("SELECT pg_backend_pid()")
      ready = Queue.new
      worker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          ready << connection.select_value("SELECT pg_backend_pid()")
          operation.call
        end
      end
      pid = ready.pop(timeout: 5)
      assert pid, "second database connection did not start"
      assert_not_equal publisher_pid, pid
      [ worker, pid ]
    end

    def lock_wait(pid, worker)
      connection = Account.lease_connection
      observer = connection.select_value("SELECT pg_backend_pid()")
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      loop do
        query = connection.uncached do
          connection.execute("SELECT pg_stat_clear_snapshot()")
          connection.select_value(<<~SQL)
            SELECT query FROM pg_stat_activity WHERE pid = #{Integer(pid)}
            AND #{Integer(observer)} = ANY(pg_blocking_pids(pid))
          SQL
        end
        return query if query
        return if worker.join(0.01)
        flunk "no PostgreSQL blocker from #{observer} to #{pid}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      end
    end

    def finish(worker)
      return unless worker
      assert worker.join(10), "second database connection did not finish"
      worker.value
    ensure
      worker&.kill&.join if worker&.alive?
    end

    def sqlstate(error)
      error.cause.result.error_field(PG::Result::PG_DIAG_SQLSTATE)
    end

    def trace(message)
      warn message if ENV["TRACE_UNLINK_LOCKS"] == "1"
    end
end
