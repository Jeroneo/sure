require "test_helper"

class AccountProviderR9RouteFenceTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    family = families(:dylan_family)
    @item = family.coinbase_items.create!(name: "Route fence", api_key: "test", api_secret: "test")
    @source = @item.coinbase_accounts.create!(name: "ADA", account_id: "route-fence-ada", currency: "ADA")
    @candidate = @item.coinbase_accounts.create!(name: "DOT", account_id: "route-fence-dot", currency: "DOT")
    @original, @destination = %w[Original Destination].map do |name|
      family.accounts.create!(name: "Route fence #{name}", currency: "EUR", balance: 60, accountable: Crypto.new(subtype: "exchange"))
    end
    @link = AccountProvider.create!(account: @original, provider: @source)
    @security = Security.create!(ticker: "R9-ROUTE-FENCE", offline: true)
    @holding = create_holding(@original)
  end

  teardown do
    @worker&.kill&.join if @worker&.alive?
    @item&.destroy!
    @tr_item&.destroy!
    [ @original, @destination ].compact.each(&:destroy!)
    @security&.destroy!
  end

  [ true, false ].each do |validate|
    [ :insert, :repoint ].each do |operation|
      test "#{operation} refuses a Coinbase destination deleted while waiting with validate #{validate}" do
        before = wallet_state
        result = after_coinbase_wait(-> { @candidate.destroy! }) do |ready, pid|
          # The committed source is still visible to this connection before
          # the locking read. Even the validated save sees a real association.
          provider = CoinbaseAccount.find(@candidate.id)
          link = operation == :insert ? AccountProvider.new(account_id: @destination.id) : AccountProvider.find(@link.id)
          link.provider = provider
          ready << [ pid, link.provider_id ]
          link.save!(validate:)
        end

        refute CoinbaseAccount.exists?(@candidate.id)
        assert_equal before, wallet_state, "#{operation} committed a route to the deleted Coinbase source"
        assert_instance_of ActiveRecord::RecordInvalid, result
        assert_includes result.record.errors[:provider], "no longer exists"
      end
    end
  end

  [ :account_id, :provider_id, :provider_type ].each do |changed_column|
    test "destroy refuses a concurrent change to #{changed_column} and leaves the replacement link and holdings attached" do
      replacement = case changed_column
      when :account_id then { account: @destination }
      when :provider_id then { provider: @candidate }
      when :provider_type
        @tr_item = @original.family.trade_republic_items.create!(name: "Route fence", phone_number: "+491****7890")
        # UUIDs are scoped to their provider tables. Keep the same ID so a
        # comparison of just the account and provider UUIDs cannot pass.
        { provider: @tr_item.trade_republic_accounts.create!(id: @source.id, name: "Portfolio", currency: "EUR", kind: :portfolio) }
      end

      old_id = @link.provider_id
      old_route = @link.attributes.slice("account_id", "provider_type", "provider_id")
      before = replacement_holding = nil
      result = after_coinbase_wait(-> do
        @link.update!(replacement)
        assert_equal [ changed_column.to_s ], @link.saved_changes.keys.intersection(old_route.keys)
        replacement_holding = create_holding(@link.account, date: Date.yesterday)
        before = wallet_state
      end, expected_source: old_id) do |ready, pid|
        stale = AccountProvider.find(@link.id)
        ready << [ pid, stale.provider_id, stale.attributes.slice(*old_route.keys) ]
        stale.destroy!
      end

      assert_equal old_route, @observed_route
      assert_equal before, wallet_state, "stale destroy deleted the replacement route or detached its holdings"
      assert_instance_of ActiveRecord::RecordNotDestroyed, result
      assert_includes result.record.errors[:base], "Link route changed; reload and try again"

      # A fresh unlink succeeds and nullifies only the associations, not the
      # retained holding values or protected cost basis.
      retained = [ @holding, replacement_holding ].map { |holding| holding.reload.attributes.except("account_provider_id") }
      AccountProvider.find(@link.id).destroy!
      refute AccountProvider.exists?(@link.id)
      assert_nil @holding.reload.account_provider_id
      assert_nil replacement_holding.reload.account_provider_id
      assert_equal retained, [ @holding, replacement_holding ].map { |holding| holding.attributes.except("account_provider_id") }
    end
  end

  test "destroy refuses a concurrent deletion of the same link" do
    result = after_coinbase_wait(-> { @link.destroy! }, expected_source: @source.id) do |ready, pid|
      stale = AccountProvider.find(@link.id)
      ready << [ pid, stale.provider_id ]
      stale.destroy!
    end
    refute AccountProvider.exists?(@link.id)
    assert_nil @holding.reload.account_provider_id
    assert_instance_of ActiveRecord::RecordNotDestroyed, result
  end

  test "a link to a retired Coinbase source can still be moved to an existing source" do
    # Model a legacy orphan without calling dependent destroy on its link.
    @source.delete
    before = @holding.reload.attributes
    @link.update!(provider: @candidate)
    assert_equal @candidate.id, @link.reload.provider_id
    assert_equal before, @holding.reload.attributes
  end

  test "a link to a retired Coinbase source can still be unlinked" do
    @source.delete
    before = @holding.reload.attributes.except("account_provider_id")
    @link.destroy!
    refute AccountProvider.exists?(@link.id)
    assert_nil @holding.reload.account_provider_id
    assert_equal before, @holding.attributes.except("account_provider_id")
  end

  private
    def create_holding(account, date: Date.current)
      account.holdings.create!(security: @security, date:, currency: "EUR", qty: 2, price: 30, amount: 60,
        account_provider: @link, cost_basis: 10, cost_basis_locked: true)
    end

    def wallet_state
      account_ids = [ @original.id, @destination.id ]
      AccountProvider.uncached do
        [ Account, AccountProvider, Holding ].map do |model|
          model.where((model == Account ? :id : :account_id) => account_ids).order(:id).map(&:attributes)
        end
      end
    end

    def after_coinbase_wait(mutation, expected_source: @candidate.id)
      AccountProvider.transaction do
        mutation.call
        ready = Queue.new
        @worker = Thread.new do
          AccountProvider.connection_pool.with_connection do |connection|
            begin
              AccountProvider.transaction do
                connection.execute("SET LOCAL lock_timeout = '8s'")
                yield ready, connection.select_value("SELECT pg_backend_pid()")
              end
            rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotDestroyed => error
              error
            end
          end
        end
        pid, source_id, @observed_route = ready.pop(timeout: 5)
        assert pid, "writer did not observe the pre-commit source or link"
        assert_equal expected_source, source_id
        assert_match(/SELECT .*FROM "coinbase_accounts" .*FOR UPDATE/, wait_for_blocker(pid))
      end
      assert @worker.join(10), "writer did not finish after commit"
      @worker.value
    end

    def wait_for_blocker(pid)
      observer = AccountProvider.lease_connection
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
          warn "pg_blocking_pids(#{pid}) includes #{blocker}: #{query}" if ENV["TRACE_COINBASE_LINK_LOCKS"] == "1"
          return query
        end
        flunk "no PostgreSQL blocker from #{blocker} to #{pid}" if @worker.join(0.01) || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      end
    end
end
