require "test_helper"

class AccountLinkDeleteRaceTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  setup do
    @user = users(:family_admin)
    @account = @user.family.accounts.create!(name: "First link vs account deletion", currency: "EUR",
      balance: 60, accountable: Investment.new(subtype: "brokerage"))
    @entry = @account.entries.create!(name: "Manual valuation", date: Date.yesterday, amount: 60,
      currency: "EUR", locked_attributes: { "name" => true }, entryable: Valuation.new)
    @balance = @account.balances.create!(date: Date.yesterday, currency: "EUR", balance: 60, cash_balance: 0)
    @security = Security.create!(ticker: "LINK-DELETE-RACE", offline: true)
    @holding = @account.holdings.create!(date: Date.yesterday, currency: "EUR", security: @security,
      qty: 2, price: 30, amount: 60, cost_basis: 10, cost_basis_source: "manual", cost_basis_locked: true)
    @financial_state = financial_state
  end

  teardown do
    @worker&.kill&.join if @worker&.alive?
    @account.reload.destroy! if @account&.persisted?
    @item&.destroy!
    @security&.destroy!
    @user&.sessions&.where(id: @session_id)&.destroy_all if @session_id
  end

  test "Trade Republic first link wins over an in-flight account DELETE" do
    sign_in @user
    @session_id = Current.session.id
    @item = @user.family.trade_republic_items.create!(name: "Link or delete", phone_number: "+491****7890")
    source = @item.trade_republic_accounts.create!(name: "Portfolio", currency: "EUR", kind: :portfolio)
    link = nil

    assert_no_enqueued_jobs(only: DestroyJob) do
      # Existing-account TR setup takes the native account before the source.
      @account.with_lock do
        source.with_lock do
          link = source.ensure_account_provider!(@account)
          assert link&.persisted?
          # DELETE's outer linked? sees no committed link; then it waits for
          # the account row that the linking transaction already owns.
          wait_on_account { delete account_path(@account) }
        end
      end
      finish_worker
    end

    assert_redirected_to account_path(@account)
    assert_equal I18n.t("accounts.destroy.cannot_delete_linked"), flash[:alert]
    assert @account.reload.active?
    assert_equal [ link.id ], @account.account_providers.ids
    assert_equal @financial_state, financial_state
  end

  test "a stale model instance cannot claim deletion after a first link commits" do
    source = coinbase_source
    link = nil
    assert_no_enqueued_jobs(only: DestroyJob) do
      source.with_lock do
        link = AccountProvider.create!(account: @account, provider: source)
        wait_on_account do
          stale = Account.find(@account.id)
          stale.account_providers.load
          refute stale.linked?
          stale.destroy_later
        end
      end
      error = finish_worker
      assert_equal "Account::LinkedDeletionConflict", error.class.name
    end

    assert @account.reload.active?
    assert_equal [ link.id ], @account.account_providers.ids
    assert_equal @financial_state, financial_state
  end

  [ true, false ].each do |validate|
    test "a deletion claim wins over Coinbase first link with validate #{validate}" do
      source = coinbase_source
      assert_deletion_wins do |stale|
        AccountProvider.new(account: stale, provider: source).save!(validate:)
      end
      refute AccountProvider.exists?(provider: source)
    end
  end

  test "a deletion claim wins over a legacy Plaid foreign-key assignment" do
    source = plaid_accounts(:one)
    assert_deletion_wins do |stale|
      stale.plaid_account = source
      stale.save!(validate: false)
    end
    assert_nil @account.plaid_account_id
  end

  private
    def coinbase_source
      @item = @user.family.coinbase_items.create!(name: "Link or delete", api_key: "test", api_secret: "test")
      @item.coinbase_accounts.create!(name: "DOT", account_id: "account-link-delete-race-dot", currency: "DOT")
    end

    def assert_deletion_wins
      assert_enqueued_jobs(1, only: DestroyJob) do
        Account.transaction do
          @account.destroy_later
          assert @account.pending_deletion?
          assert_no_enqueued_jobs(only: DestroyJob)
          wait_on_account do
            stale = Account.find(@account.id)
            assert stale.active?
            yield stale
          end
        end
        error = finish_worker
        assert @account.reload.pending_deletion?
        refute @account.linked?, "a link committed after the deletion claim"
        assert_kind_of ActiveRecord::RecordInvalid, error
      end
      assert_enqueued_with job: DestroyJob, args: [ @account ]
      assert_equal @financial_state, financial_state
    end

    def financial_state
      [ @entry.reload.attributes, @balance.reload.attributes, @holding.reload.attributes ]
    end

    def wait_on_account(&operation)
      ready = Queue.new
      @worker = Thread.new do
        Account.connection_pool.with_connection do |connection|
          connection.execute("SET lock_timeout = '8s'")
          ready << connection.select_value("SELECT pg_backend_pid()")
          operation.call
        rescue StandardError => error
          error
        ensure
          connection.execute("RESET lock_timeout")
        end
      end
      pid = ready.pop(timeout: 5)
      assert pid, "writer did not obtain a PostgreSQL connection"
      observer = Account.lease_connection
      blocker = observer.select_value("SELECT pg_backend_pid()")
      assert_not_equal blocker, pid
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      loop do
        query = observer.uncached do
          observer.execute("SELECT pg_stat_clear_snapshot()")
          observer.select_value(<<~SQL)
            SELECT query FROM pg_stat_activity WHERE pid = #{Integer(pid)}
            AND #{Integer(blocker)} = ANY(pg_blocking_pids(pid))
          SQL
        end
        if query
          warn "pg_blocking_pids(#{pid}) includes #{blocker}: #{query}" if ENV["TRACE_ACCOUNT_LINK_DELETE"] == "1"
          # A legacy assignment can first block at UPDATE on the unfixed code.
          assert_match(/(?:SELECT.*FROM|UPDATE) "accounts"/, query)
          return
        end
        flunk "no PostgreSQL account wait for writer #{pid}" if @worker.join(0.01) || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      end
    end

    def finish_worker
      assert @worker.join(10), "writer did not finish after the account lock was released"
      @worker.value
    end
end
