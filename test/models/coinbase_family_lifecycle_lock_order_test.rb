require "test_helper"

class CoinbaseFamilyLifecycleLockOrderTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @workers = []
    @family, @user = new_family("Lifecycle")
    @other_family, other_user = new_family("Unrelated")
    @item, @source, @account, @link = coinbase_graph(@family, @user)
    @other_graph = coinbase_graph(@other_family, other_user)
    @security = Security.create!(ticker: "CB-FAMILY-LIFECYCLE", offline: true)
    @holding = @account.holdings.create!(security: @security, date: Date.current, currency: "EUR", qty: 2,
      price: 30, amount: 60, cost_basis: 10, cost_basis_source: "manual", cost_basis_locked: true,
      account_provider: @link)
    @entry = @account.entries.create!(entryable: Valuation.new, name: "Opening", date: Date.yesterday, amount: 60, currency: "EUR")
    @balance = @account.balances.create!(date: Date.yesterday, currency: "EUR", balance: 60, cash_balance: 0)
  end

  teardown do
    @workers.each { |worker| worker.kill.join if worker.alive? }
    [ @family, @other_family ].compact.each { |family| Family.find_by(id: family.id)&.destroy! }
    @security&.destroy!
  end

  %i[reset destroy purge].each do |path|
    test "#{path} waits for Coinbase publication before touching native financial rows" do
      mix_simplefin!
      before = @other_graph.map(&:attributes)
      worker = query = probe = nil
      @item.with_lock do
        @source.lock!
        worker, pid = on_other_connection { run_path(path) }
        query = blocking_query(pid, worker)
        # Scope each probe to a savepoint; a NOWAIT failure must not abort the
        # publisher's outer transaction or hide the later probes.
        probe = [ @account, @link, @holding, @entry, @balance ].map { |row| lock_probe(row) }
        trace("#{path} NOWAIT account/link/holding/entry/balance=#{probe.inspect}")
      end
      finish(worker)

      assert_equal Array.new(5, "available"), probe
      assert_match(/SELECT .*FROM "coinbase_items".*FOR UPDATE/, query.to_s)
      [ @item, @source, @account, @link, @holding, @entry, @balance, @simplefin, @simplefin_source, @simplefin_link ].each do |row|
        assert_not row.class.exists?(row.id), "#{row.class} survived #{path}"
      end
      assert_equal path == :reset, Family.exists?(@family.id)
      assert_equal path == :reset, User.exists?(@user.id)
      assert_equal before, @other_graph.map { |row| row.reload.attributes }
    end
  end

  test "reset takes the FinanceKit item first without blocking its family foreign key or native account" do
    item = @family.financekit_items.create!(user: @user, publisher_id: SecureRandom.uuid,
      enrollment_id: SecureRandom.uuid, enrollment_digest: "a" * 64, consent: {})
    worker = query = probe = nil
    item.with_lock do
      worker, pid = on_other_connection { run_path(:reset) }
      query = blocking_query(pid, worker)
      probe = [ lock_probe(@account), lock_probe(@holding), lock_probe(@family, "FOR KEY SHARE NOWAIT") ]
      trace("FinanceKit NOWAIT account/holding/family key share=#{probe.inspect}")
    end
    finish(worker)
    assert_equal Array.new(3, "available"), probe
    assert_match(/SELECT .*FROM "financekit_items".*FOR UPDATE/, query.to_s)
    assert_not FinancekitItem.exists?(item.id)
    assert_not Holding.exists?(@holding.id)
  end

  test "reset waits for even an unlinked Coinbase source before native accounts" do
    unlinked = @item.coinbase_accounts.create!(name: "Unlinked", currency: "SOL", account_id: SecureRandom.uuid)
    worker = query = probe = nil
    unlinked.with_lock do
      worker, pid = on_other_connection { run_path(:reset) }
      query = blocking_query(pid, worker)
      probe = lock_probe(@account)
    end
    finish(worker)
    assert_match(/SELECT .*FROM "coinbase_accounts".*ORDER BY "coinbase_accounts"\."id" ASC FOR UPDATE/, query.to_s)
    assert_equal "available", probe
    assert_not CoinbaseAccount.exists?(unlinked.id)
  end

  test "reset revalidates a same-ID route changed while waiting on the native account" do
    mix_simplefin!
    replacement = @simplefin.simplefin_accounts.create!(name: "Replacement", account_id: "replacement", currency: "EUR",
      account_type: "checking", current_balance: 60)
    worker = query = nil
    @account.with_lock do
      worker, pid = on_other_connection { run_path(:reset) }
      query = blocking_query(pid, worker)
      @simplefin_link.update!(provider: replacement)
    end
    assert_match(/SELECT .*FROM "accounts".*FOR UPDATE/, query.to_s)
    assert_raises(Family::FinancialLifecycleFence::ClosureChanged) { finish(worker) }
    assert_equal replacement.id, @simplefin_link.reload.provider_id
    assert_equal @link.id, @holding.reload.account_provider_id
    assert Entry.exists?(@entry.id)
  end

  test "reset refuses busy SimpleFIN source instead of waiting on it with the native account held" do
    mix_simplefin!
    @simplefin_source.with_lock do
      worker, = on_other_connection { run_path(:reset) }
      error = assert_raises(ActiveRecord::LockWaitTimeout) { finish(worker) }
      state = error.cause.result.error_field(PG::Result::PG_DIAG_SQLSTATE)
      trace("SimpleFIN source NOWAIT SQLSTATE=#{state}")
      assert_equal "55P03", state
      assert_match(/simplefin_accounts/, error.message)
      assert_equal "available", lock_probe(@account)
      assert_equal "available", lock_probe(@holding)
    end
    assert_equal @simplefin_source.id, @simplefin_link.reload.provider_id
    run_path(:reset)
    assert_not SimplefinAccount.exists?(@simplefin_source.id)
    assert_not Holding.exists?(@holding.id)
  end

  test "family destroy waits on the native account without taking Trade Republic item or source locks" do
    item = @family.trade_republic_items.create!(name: "Lifecycle TR", phone_number: "+491000000000")
    source = item.trade_republic_accounts.create!(name: "Portfolio", currency: "EUR", kind: :portfolio)
    AccountProvider.create!(account: @account, provider: source)
    worker = query = probe = nil
    @account.with_lock do
      worker, pid = on_other_connection { run_path(:destroy) }
      query = blocking_query(pid, worker)
      probe = [ lock_probe(item), lock_probe(source), lock_probe(@holding) ]
    end
    finish(worker)
    assert_match(/SELECT .*FROM "accounts".*FOR UPDATE/, query.to_s)
    assert_equal Array.new(3, "available"), probe
    assert_not TradeRepublicItem.exists?(item.id)
    assert_not TradeRepublicAccount.exists?(source.id)
  end

  test "another family's Coinbase item lock does not block reset" do
    @other_graph.first.with_lock do
      worker, = on_other_connection { run_path(:reset) }
      assert worker.join(5), "reset waited on an unrelated family"
      worker.value
    end
    assert_not CoinbaseItem.exists?(@item.id)
    assert CoinbaseItem.exists?(@other_graph.first.id)
  end

  test "dry run and absent confirmation do not lock or mutate" do
    sql = capture_sql_queries do
      preview = Family::FinancialDataReset.new(family: @family).call
      assert_equal 1, preview.before_counts.fetch(:accounts)
      assert_equal 1, preview.before_counts.fetch(:holdings)
      assert_equal preview.before_counts, preview.after_counts
      assert preview.deleted_counts.values.all?(&:zero?)
      assert_raises(Family::FinancialDataReset::ConfirmationRequiredError) do
        Family::FinancialDataReset.new(family: @family, dry_run: false).call
      end
    end
    assert_empty sql.grep(/\b(?:FOR UPDATE|FOR NO KEY UPDATE|INSERT|UPDATE|DELETE|LOCK)\b/i)
  end

  private
    def new_family(name)
      family = Family.create!(name: name, currency: "EUR", locale: "en")
      user = family.users.create!(email: "#{name.downcase}-#{SecureRandom.hex(8)}@example.test", role: :admin,
        password: "synthetic lifecycle password")
      [ family, user ]
    end

    def coinbase_graph(family, user)
      item = family.coinbase_items.create!(name: "Lifecycle Coinbase", api_key: "test", api_secret: "test")
      source = item.coinbase_accounts.create!(name: "Wallet", currency: "BTC", account_id: SecureRandom.uuid)
      account = family.accounts.create!(name: "Wallet", owner: user, currency: "EUR", balance: 60,
        accountable: Crypto.new(subtype: "exchange"))
      link = AccountProvider.create!(account: account, provider: source)
      [ item, source, account, link ]
    end

    def mix_simplefin!
      @simplefin = @family.simplefin_items.create!(name: "Mixed SimpleFIN", access_url: "https://example.test/simplefin")
      @simplefin_source = @simplefin.simplefin_accounts.create!(name: "Legacy", account_id: "mixed", currency: "EUR",
        account_type: "checking", current_balance: 60)
      @account.update!(simplefin_account: @simplefin_source)
      @simplefin_link = AccountProvider.create!(account: @account, provider: @simplefin_source)
    end

    def run_path(path)
      case path
      when :reset then FamilyResetJob.perform_now(Family.find(@family.id))
      when :destroy then Family.find(@family.id).destroy!
      when :purge then UserPurgeJob.perform_now(User.find(@user.id))
      end
    end

    def on_other_connection(&operation)
      ready = Queue.new
      worker = Thread.new do
        Thread.current.report_on_exception = false
        Account.with_connection do |connection|
          connection.execute("SET statement_timeout = '15s'")
          ready << connection.select_value("SELECT pg_backend_pid()")
          operation.call
        ensure
          connection.execute("RESET statement_timeout")
        end
      end
      @workers << worker
      pid = ready.pop(timeout: 5)
      assert pid, "second database connection did not start"
      assert_not_equal Account.lease_connection.select_value("SELECT pg_backend_pid()"), pid
      [ worker, pid ]
    end

    def blocking_query(pid, worker)
      connection = Account.lease_connection
      blocker = connection.select_value("SELECT pg_backend_pid()")
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      loop do
        query = connection.uncached do
          connection.execute("SELECT pg_stat_clear_snapshot()")
          connection.select_value(<<~SQL)
            SELECT query FROM pg_stat_activity WHERE pid = #{Integer(pid)}
              AND #{Integer(blocker)} = ANY(pg_blocking_pids(pid))
          SQL
        end
        if query
          trace("pg_blocking_pids(#{pid}) includes #{blocker}: #{query}")
          return query
        end
        return if worker.join(0.01)
        flunk "no PostgreSQL blocker from #{blocker} to #{pid}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      end
    end

    def lock_probe(row, lock = "FOR UPDATE NOWAIT")
      row.class.transaction(requires_new: true) do
        row.class.lock(lock).find(row.id)
        raise ActiveRecord::Rollback # observe, do not retain probe locks
      end
      "available"
    rescue ActiveRecord::LockWaitTimeout => error
      error.cause.result.error_field(PG::Result::PG_DIAG_SQLSTATE)
    end

    def finish(worker)
      assert worker.join(20), "PostgreSQL worker did not finish"
      worker.value
    end

    def trace(message)
      warn message if ENV["TRACE_FAMILY_LIFECYCLE_LOCKS"] == "1"
    end
end
