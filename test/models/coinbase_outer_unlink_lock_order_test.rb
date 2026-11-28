require "test_helper"

class CoinbaseOuterUnlinkLockOrderTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  setup do
    @workers = []
    @accounts = []
    @user = users(:family_admin)
    @family = @user.family
    @item = @family.coinbase_items.create!(name: "Outer unlink", api_key: "test", api_secret: "test")
    @wallet = new_wallet("Linked")
    @source = new_source("Linked", id: "eeeeeeee-eeee-4eee-beee-eeeeeeeeeeee")
    @link = AccountProvider.create!(account: @wallet, provider: @source)
    @security = Security.create!(ticker: "CB-OUTER-UNLINK", offline: true)
    @holding = new_holding(@wallet, @link)
    @entry = @wallet.entries.create!(name: "Retained", date: Date.yesterday, amount: 60, currency: "EUR",
      locked_attributes: { "name" => true }, entryable: Valuation.new)
    @balance = @wallet.balances.create!(date: Date.yesterday, currency: "EUR", balance: 60, cash_balance: 0)
  end

  teardown do
    @workers.each { |worker| worker.kill.join if worker.alive? }
    @item.destroy! if @item && CoinbaseItem.exists?(@item.id)
    @tr_item&.destroy!
    @accounts.each(&:destroy!)
    @security&.destroy!
    @tr_security&.destroy!
  end

  test "web unlink lets a publisher holding the Coinbase wallet acquire the native account" do
    sign_in @user
    before = financial_state
    worker = reciprocal = wait = probe = nil
    publisher = backend_pid
    deadlocks = observe_deadlocks do
      @item.with_lock do
        @source.lock!
        worker, pid = on_other_connection { delete unlink_account_path(@wallet) }
        wait = blocking_query(pid, worker)
        probe = lock_probe(Account, @wallet.id)
        trace("web account NOWAIT=#{probe}")
        reciprocal, = on_other_connection { reciprocal_blockers(publisher, pid) } if probe != "available"
        Account.lock.find(@wallet.id)
      end
    rescue ActiveRecord::Deadlocked => error
      trace("web publisher SQLSTATE=#{sqlstate(error)}")
    ensure
      finish(worker)
    end
    trace("web reciprocal=#{finish(reciprocal).inspect} deadlocks=#{deadlocks.inspect}")
    assert_equal [ "available", [] ], [ probe, deadlocks ]
    assert wallet_lock?(wait), "expected wallet lock, got #{wait.inspect}"
    assert_redirected_to accounts_path
    assert_equal I18n.t("accounts.unlink.success"), flash[:notice]
    assert_detached
    assert_equal before, financial_state
  end

  test "bulk unlink waits before nullifying holdings owned by publication" do
    before = financial_state
    worker = reciprocal = wait = probe = results = nil
    publisher = backend_pid
    deadlocks = observe_deadlocks do
      with_publication_locks do
        worker, pid = on_other_connection { CoinbaseItem.find(@item.id).unlink_all! }
        wait = blocking_query(pid, worker)
        probe = lock_probe(Holding, @holding.id)
        trace("bulk holding NOWAIT=#{probe}")
        reciprocal, = on_other_connection { reciprocal_blockers(publisher, pid) } if probe != "available"
        Holding.lock.find(@holding.id)
      end
    rescue ActiveRecord::Deadlocked => error
      trace("bulk publisher SQLSTATE=#{sqlstate(error)}")
    ensure
      results = finish(worker)
    end
    trace("bulk reciprocal=#{finish(reciprocal).inspect} deadlocks=#{deadlocks.inspect} result=#{results.first[:error].to_s.lines.first&.strip.inspect}")
    assert_equal [ "available", [] ], [ probe, deadlocks ]
    assert wallet_lock?(wait), "expected wallet lock, got #{wait.inspect}"
    assert_equal [ result_for(@source, @link) ], results
    assert_detached
    assert_equal before, financial_state
    assert_equal [ result_for(@source) ], @item.unlink_all!
  end

  [ :job, :direct ].each do |entrypoint|
    test "#{entrypoint} item destroy takes the item before dependent wallets or financial rows" do
      @item.update!(scheduled_for_deletion: true) if entrypoint == :job
      before = financial_state
      worker = reciprocal = wait = probe = nil
      publisher = backend_pid
      deadlocks = observe_deadlocks do
        @item.with_lock do
          worker, pid = on_other_connection do
            item = CoinbaseItem.find(@item.id)
            entrypoint == :job ? DestroyJob.new.perform(item) : item.destroy!
          end
          wait = blocking_query(pid, worker)
          probe = lock_probe(Holding, @holding.id)
          trace("#{entrypoint} holding NOWAIT=#{probe}")
          reciprocal, = on_other_connection { reciprocal_blockers(publisher, pid) } unless item_lock?(wait)
          @source.lock!
        end
      rescue ActiveRecord::Deadlocked => error
        trace("#{entrypoint} raised SQLSTATE=#{sqlstate(error)}")
      ensure
        finish(worker)
      end
      trace("#{entrypoint} reciprocal=#{finish(reciprocal).inspect} deadlocks=#{deadlocks.inspect}")
      assert_equal [ "available", [] ], [ probe, deadlocks ]
      assert item_lock?(wait), "expected item lock, got #{wait.inspect}"
      assert_not CoinbaseItem.exists?(@item.id)
      assert_detached(source_retained: false)
      assert_equal before, financial_state
    end
  end

  test "direct item destroy locks even the first unlinked wallet before dependent callbacks" do
    # Create the lower UUID second. The link and holding belong to the higher UUID.
    first = new_source("Unlinked", id: "11111111-1111-4111-8111-111111111111")
    before = financial_state
    worker = wait = probe = nil
    first.with_lock do
      worker, pid = on_other_connection { CoinbaseItem.find(@item.id).destroy! }
      wait = blocking_query(pid, worker)
      probe = lock_probe(Holding, @holding.id)
      trace("direct first wallet holding NOWAIT=#{probe}")
    end
    finish(worker)
    assert_match(/SELECT.*"coinbase_accounts".*ORDER BY "coinbase_accounts"\."id" ASC FOR UPDATE/, wait.to_s)
    assert_equal "available", probe
    assert_not CoinbaseAccount.exists?(first.id)
    assert_detached(source_retained: false)
    assert_equal before, financial_state
  end

  [ :repoint, :replacement ].each do |change|
    test "web unlink refuses a #{change} to the captured Coinbase route after waiting" do
      sign_in @user
      other_source = new_source("Next")
      before = financial_state
      worker = wait = new_link = nil
      with_publication_locks do
        worker, pid = on_other_connection { delete unlink_account_path(@wallet) }
        wait = blocking_query(pid, worker)
        new_link = if change == :repoint
          @link.tap { |link| link.update!(provider: other_source) }
        else
          replace_link(@source)
        end
      end
      finish(worker)
      assert_redirected_to account_path(@wallet)
      assert flash[:alert].present?
      assert wallet_lock?(wait), "expected wallet lock, got #{wait.inspect}"
      assert_equal(change == :repoint ? other_source.id : @source.id, new_link.reload.provider_id)
      assert_equal new_link.id, @holding.reload.account_provider_id
      assert_equal before, financial_state
    end
  end

  test "bulk dry run previews without locks or writes" do
    before = financial_state
    sql = capture_sql_queries { assert_equal [ result_for(@source, @link) ], @item.unlink_all!(dry_run: true) }
    assert_empty sql.grep(/\b(?:INSERT|UPDATE|DELETE|LOCK)\b/i)
    assert_equal @link.id, @holding.reload.account_provider_id
    assert_equal before, financial_state
  end

  test "bulk unlink reports a stale same-ID native repoint and continues with the next source" do
    destination = new_wallet("Destination")
    next_source = new_source("Other", id: "ffffffff-ffff-4fff-bfff-ffffffffffff")
    next_wallet = new_wallet("Other")
    next_link = AccountProvider.create!(account: next_wallet, provider: next_source)
    next_holding = new_holding(next_wallet, next_link)
    before = financial_state
    worker = wait = nil
    with_publication_locks do
      worker, pid = on_other_connection { @item.unlink_all! }
      wait = blocking_query(pid, worker)
      @link.update!(account: destination)
    end
    stale, success = finish(worker)
    assert_equal result_for(@source, @link), stale.except(:error)
    assert_match(/links changed/, stale[:error].to_s)
    assert_equal result_for(next_source, next_link), success
    assert wallet_lock?(wait), "expected wallet lock, got #{wait.inspect}"
    assert_equal destination.id, @link.reload.account_id
    assert_equal @link.id, @holding.reload.account_provider_id
    assert_not AccountProvider.exists?(next_link.id)
    assert_nil next_holding.reload.account_provider_id
    assert_equal before, financial_state
  end

  test "bulk unlink reports a replacement committed after capture and leaves it attached" do
    before = financial_state
    captured = Queue.new
    release = Queue.new
    worker = replacement = nil
    observer = lambda do |*, payload|
      next unless Thread.current[:coinbase_unlink_capture] && payload[:sql].match?(/SELECT .* FROM "account_providers" WHERE/)
      Thread.current[:coinbase_unlink_capture] = false
      captured << true
      raise "timed out releasing the unlink snapshot" unless release.pop(timeout: 10)
    end
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
      worker, = on_other_connection do
        Thread.current[:coinbase_unlink_capture] = true
        @item.unlink_all!
      end
      assert captured.pop(timeout: 5), "bulk unlink did not capture its link routes"
      replacement = replace_link(@source)
    ensure
      release << true
    end
    stale, = finish(worker)
    assert_equal result_for(@source, @link), stale.except(:error)
    assert_match(/links changed/, stale[:error].to_s)
    assert_equal @source.id, replacement.reload.provider_id
    assert_equal replacement.id, @holding.reload.account_provider_id
    assert_equal before, financial_state
  end

  test "web unlink leaves unrelated Trade Republic data intact and retains its own TR holding provenance" do
    @tr_item = @family.trade_republic_items.create!(name: "Outer unlink control", phone_number: "+491****7890")
    @tr_security = Security.create!(ticker: "TR-OUTER-UNLINK", offline: true)
    other = new_wallet("Unrelated")
    unrelated_source = @tr_item.trade_republic_accounts.create!(name: "Unrelated", currency: "EUR", kind: :crypto)
    unrelated_link = AccountProvider.create!(account: other, provider: unrelated_source)
    unrelated_holding = new_holding(other, unrelated_link)
    tr_source = @tr_item.trade_republic_accounts.create!(name: "Mixed", currency: "EUR", kind: :portfolio)
    tr_link = AccountProvider.create!(account: @wallet, provider: tr_source)
    tr_holding = new_holding(@wallet, tr_link, date: Date.yesterday, security: @tr_security)
    manual = new_holding(@wallet, nil, security: @tr_security)
    sign_in @user

    delete unlink_account_path(@wallet)

    assert_redirected_to accounts_path
    assert_detached
    assert_nil tr_holding.reload.account_provider_id
    assert_equal({ "name" => true, AccountProvider::DETACHED_TRADE_REPUBLIC_HOLDING_IDS => [ tr_holding.id ],
      AccountProvider::DETACHED_TRADE_REPUBLIC_MANUAL_IDS => [ manual.id ] }, @wallet.reload.locked_attributes)
    assert TradeRepublicAccount.exists?(tr_source.id)
    assert_equal unrelated_link.id, unrelated_holding.reload.account_provider_id
    assert_equal({ "name" => true }, other.reload.locked_attributes)
  end

  test "lock observer waits for a stable query rather than reporting the preceding statement" do
    item_query = 'SELECT "coinbase_items"."id" FROM "coinbase_items" FOR UPDATE'
    wallet_query = 'SELECT "coinbase_accounts"."id" FROM "coinbase_accounts" ORDER BY "coinbase_accounts"."id" ASC FOR UPDATE'
    assert_equal wallet_query, observe_query_sequence(item_query, wallet_query, wallet_query)
  end

  test "lock observer does not conceal a stable unexpected item wait" do
    item_query = 'SELECT "coinbase_items"."id" FROM "coinbase_items" FOR UPDATE'
    assert_equal item_query, observe_query_sequence(item_query, item_query)
  end

  private
    def observe_query_sequence(*queries)
      connection = Object.new
      last_query = queries.last
      connection.define_singleton_method(:uncached) { |&block| block.call }
      connection.define_singleton_method(:execute) do |sql|
        raise "unexpected observation statement" unless sql == "SELECT pg_stat_clear_snapshot()"
      end
      connection.define_singleton_method(:select_value) do |sql|
        next 111 if sql == "SELECT pg_backend_pid()"
        raise "unexpected observation query" unless sql.include?("SELECT query FROM pg_stat_activity")

        queries.shift || last_query
      end
      worker = stub(join: nil)
      Account.stub(:lease_connection, connection) { blocking_query(222, worker) }
    end

    def new_wallet(name)
      @family.accounts.create!(name: "Coinbase outer #{name}", owner: @user, currency: "EUR", balance: 60,
        accountable: Crypto.new(subtype: "exchange"), locked_attributes: { "name" => true }).tap { |account| @accounts << account }
    end

    def new_source(name, id: SecureRandom.uuid)
      @item.coinbase_accounts.create!(id: id, name: name, currency: "ADA", account_id: id)
    end

    def new_holding(wallet, link, date: Date.current, security: @security)
      wallet.holdings.create!(security: security, provider_security_id: security.id, security_locked: true,
        external_id: link&.id, date: date, currency: "EUR", qty: 2, price: 30, amount: 60, account_provider: link,
        cost_basis: 10, cost_basis_source: "manual", cost_basis_locked: true)
    end

    def replace_link(source)
      @link.destroy!
      AccountProvider.create!(account: @wallet, provider: source).tap do |link|
        @holding.reload.update_column(:account_provider_id, link.id)
      end
    end

    def result_for(source, *links)
      { provider_account_id: source.id, name: source.name, provider_link_ids: links.map(&:id) }
    end

    def assert_detached(source_retained: true)
      assert_equal source_retained, CoinbaseAccount.exists?(@source.id)
      assert_not AccountProvider.exists?(@link.id)
      assert_nil @holding.reload.account_provider_id
    end

    def financial_state
      [ @wallet.reload.attributes, @entry.reload.attributes, @entry.entryable.reload.attributes, @balance.reload.attributes,
        @holding.reload.attributes.except("account_provider_id") ]
    end

    def with_publication_locks
      routes = CoinbaseAccount.publication_routes(@item)
      @item.with_lock do
        CoinbaseAccount.lock_publication_routes!(@item, routes)
        yield
      end
    end

    def wallet_lock?(sql)
      sql.to_s.match?(/SELECT.*"coinbase_accounts".*FOR UPDATE/)
    end

    def item_lock?(sql)
      sql.to_s.match?(/SELECT.*"coinbase_items".*FOR UPDATE/)
    end

    def backend_pid
      Account.lease_connection.select_value("SELECT pg_backend_pid()")
    end

    def on_other_connection(&operation)
      caller_pid = backend_pid
      ready = Queue.new
      worker = Thread.new do
        Account.connection_pool.with_connection do |connection|
          connection.execute("SET statement_timeout = '15s'")
          ready << backend_pid
          operation.call
        ensure
          connection.execute("RESET statement_timeout")
        end
      end
      @workers << worker
      pid = ready.pop(timeout: 5)
      assert pid, "second database connection did not start"
      assert_not_equal caller_pid, pid
      [ worker, pid ]
    end

    def blocking_query(pid, worker)
      connection = Account.lease_connection
      blocker = backend_pid
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      previous_query = nil
      loop do
        query = connection.uncached do
          connection.execute("SELECT pg_stat_clear_snapshot()")
          connection.select_value(<<~SQL)
            SELECT query FROM pg_stat_activity WHERE pid = #{Integer(pid)}
            AND #{Integer(blocker)} = ANY(pg_blocking_pids(pid))
          SQL
        end
        # Activity text and the live blocker graph are separate observations.
        # Require two matching fresh samples, without preferring a lock type.
        if query && query == previous_query
          trace("pg_blocking_pids(#{pid}) includes #{blocker}: #{query}")
          return query
        end
        previous_query = query
        return if worker.join(0.01)
        flunk "no PostgreSQL blocker from #{blocker} to #{pid}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      end
    end

    def reciprocal_blockers(publisher, unlinker)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
      loop do
        rows = Account.uncached do
          Account.lease_connection.select_rows(<<~SQL).to_h
            SELECT pid, pg_blocking_pids(pid)::text FROM unnest(ARRAY[#{Integer(publisher)}, #{Integer(unlinker)}]) AS p(pid)
          SQL
        end
        return rows if rows == { publisher => "{#{unlinker}}", unlinker => "{#{publisher}}" }
        return if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.01
      end
    end

    def lock_probe(model, id)
      model.transaction(requires_new: true) { model.lock("FOR UPDATE NOWAIT").find(id) }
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

    def finish(worker)
      return unless worker
      assert worker.join(20), "PostgreSQL worker did not finish"
      worker.value
    rescue ActiveRecord::Deadlocked => error
      trace("unlink/destroy raised #{error.class} SQLSTATE=#{sqlstate(error)}")
    end

    def sqlstate(error)
      error.cause.result.error_field(PG::Result::PG_DIAG_SQLSTATE)
    end

    def trace(message)
      warn message if ENV["TRACE_UNLINK_LOCKS"] == "1"
    end
end
