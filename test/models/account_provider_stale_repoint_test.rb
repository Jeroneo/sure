require "test_helper"

class AccountProviderStaleRepointTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    family = families(:dylan_family)
    @item = family.coinbase_items.create!(name: "Stale repoint", api_key: "test", api_secret: "test")
    @source = @item.coinbase_accounts.create!(name: "ADA", account_id: "stale-repoint-ada", currency: "ADA")
    @replacement = @item.coinbase_accounts.create!(name: "DOT", account_id: "stale-repoint-dot", currency: "DOT")
    @accounts = %w[Original Destination].map do |name|
      family.accounts.create!(name: "Stale repoint #{name}", currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
    end
    @original, @destination = @accounts
    @link = AccountProvider.create!(account: @original, provider: @source)
  end

  teardown do
    @worker&.kill&.join if @worker&.alive?
    @item&.destroy!
    @tr_item&.destroy!
    @accounts&.each(&:destroy!)
  end

  [ true, false ].each do |validate|
    test "provider substitution blocks an account-only save with validate #{validate}" do
      stale = AccountProvider.find(@link.id)
      @link.update!(provider: @replacement)
      expected = [ @original.id, "CoinbaseAccount", @replacement.id ]
      assert_equal expected, persisted_route

      stale.account_id = @destination.id
      assert_equal [ "account_id" ], stale.changed_attribute_names_to_save
      assert_refused(expected, attempt_save(stale, validate:))
    end

    test "account substitution blocks a provider-only save with validate #{validate}" do
      stale = AccountProvider.find(@link.id)
      @link.update!(account: @destination)
      expected = [ @destination.id, "CoinbaseAccount", @source.id ]
      assert_equal expected, persisted_route

      stale.provider = @replacement
      assert_equal [ "provider_id" ], stale.changed_attribute_names_to_save
      assert_refused(expected, attempt_save(stale, validate:))
    end

    test "source lock wait rechecks a committed substitution with validate #{validate}" do
      ready = Queue.new
      expected = [ @original.id, "CoinbaseAccount", @replacement.id ]
      AccountProvider.transaction do
        @link.update!(provider: @replacement)
        assert_equal expected, persisted_route

        # The other connection still loads the old provider while the new one
        # is uncommitted. It must wait on the old source, not the link UPDATE.
        @worker = Thread.new do
          AccountProvider.connection_pool.with_connection do |connection|
            AccountProvider.transaction do
              connection.execute("SET LOCAL lock_timeout = '8s'")
              stale = AccountProvider.find(@link.id)
              stale.account_id = @destination.id
              ready << [ connection.select_value("SELECT pg_backend_pid()"), stale.provider_id, stale.changed_attribute_names_to_save ]
              attempt_save(stale, validate:)
            end
          end
        end
        pid, source_id, changes = ready.pop(timeout: 5)
        assert pid, "stale writer did not load the link"
        assert_equal @source.id, source_id
        assert_equal [ "account_id" ], changes
        assert_match(/SELECT .*FROM "coinbase_accounts" .*FOR UPDATE/, wait_for_blocker(pid))
      end

      assert @worker.join(10), "stale writer did not finish after the substitution committed"
      assert_refused(expected, @worker.value)
    end
  end

  test "provider type alone is part of the expected route even when the provider UUID is unchanged" do
    @tr_item = @original.family.trade_republic_items.create!(name: "Stale repoint", phone_number: "+491****7890")
    replacement = @tr_item.trade_republic_accounts.create!(id: @source.id, name: "Portfolio", currency: "EUR", kind: :portfolio)
    stale = AccountProvider.find(@link.id)
    @link.provider = replacement
    assert_equal [ "provider_type" ], @link.changed_attribute_names_to_save
    @link.save!
    expected = [ @original.id, "TradeRepublicAccount", @source.id ]
    assert_equal expected, persisted_route

    stale.account_id = @destination.id
    assert_equal [ "account_id" ], stale.changed_attribute_names_to_save
    assert_refused(expected, attempt_save(stale, validate: true))
  end

  test "unchanged route and current repoints remain writable" do
    current = AccountProvider.find(@link.id)
    timestamp = current.updated_at.change(usec: 0) + 1.second
    current.update!(updated_at: timestamp)
    assert_equal timestamp, AccountProvider.find(@link.id).updated_at
    assert_equal [ @original.id, "CoinbaseAccount", @source.id ], persisted_route

    current.update!(provider: @replacement)
    assert_equal [ @original.id, "CoinbaseAccount", @replacement.id ], persisted_route

    current.account_id = @destination.id
    assert current.save!(validate: false)
    assert_equal [ @destination.id, "CoinbaseAccount", @replacement.id ], persisted_route
  end

  private
    def persisted_route
      AccountProvider.uncached { AccountProvider.where(id: @link.id).pick(:account_id, :provider_type, :provider_id) }
    end

    def attempt_save(link, validate:)
      link.save!(validate:)
    rescue ActiveRecord::RecordInvalid => error
      error
    end

    def assert_refused(expected, result)
      actual = persisted_route
      if ENV["TRACE_ACCOUNT_PROVIDER_STALE_REPOINT"] == "1"
        warn "link=#{@link.id} expected=#{expected.inspect} persisted=#{actual.inspect} result=#{result.inspect}"
      end
      assert_equal expected, actual, "stale save changed the committed route of link #{@link.id}"
      assert_kind_of ActiveRecord::RecordInvalid, result
      assert_includes result.record.errors[:base], "Link route changed; reload and try again"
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
          warn "pg_blocking_pids(#{pid}) includes #{blocker}: #{query}" if ENV["TRACE_ACCOUNT_PROVIDER_STALE_REPOINT"] == "1"
          return query
        end
        flunk "no PostgreSQL blocker from #{blocker} to #{pid}" if @worker.join(0.01) || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      end
    end
end
