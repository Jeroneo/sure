require "test_helper"
require "openssl"

class CoinbaseFirstLinkRaceTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    family = families(:dylan_family)
    @item = family.coinbase_items.create!(name: "First link race", api_key: "test",
      api_secret: OpenSSL::PKey::EC.generate("prime256v1").to_pem)
    @wallet = @item.coinbase_accounts.create!(name: "Linked ADA", account_id: "first-link-race-ada", currency: "ADA")
    @unlinked = @item.coinbase_accounts.create!(name: "Unlinked DOT", account_id: "first-link-race-dot", currency: "DOT")
    @accounts = %w[Original Destination].map do |name|
      family.accounts.create!(name: "Coinbase race #{name}", currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
    end
    @original, @destination = @accounts
    @link = AccountProvider.create!(account: @original, provider: @wallet)
    @securities = %w[ADA DOT].filter_map do |asset|
      next if Security.exists?(ticker: "#{asset}EUR", exchange_operating_mic: "BNCX") ||
              Security.exists?(ticker: "CRYPTO:#{asset}", exchange_operating_mic: "XCBS")

      Security.create!(ticker: "CRYPTO:#{asset}", exchange_operating_mic: "XCBS", name: asset, offline: true)
    end
  end

  teardown do
    @item&.destroy!
    @accounts&.each(&:destroy!)
    @securities&.each(&:destroy!)
  end

  [ true, false ].each do |validate|
    test "a first link with validate #{validate} cannot commit after route revalidation but before publication" do
      stub_source
      observed, wait, link_id = publish_while_mutating do
        create_first_link(validate:).id
      end

      assert_equal 25, @original.reload.balance
      assert_equal 25, @original.holdings.sole.amount
      assert_empty @destination.holdings
      assert_equal 0, @destination.reload.balance
      assert_equal [ @wallet.id, @unlinked.id ].sort, CoinbaseAccount.publication_routes(@item).map(&:wallet_id).sort
      assert_equal @destination.id, AccountProvider.find(link_id).account_id
      trace("first link validate=#{validate}: routes at publication=#{observed.size}; committed holding=#{@original.holdings.sole.amount.to_s('F')}; destination holding count=#{@destination.holdings.count}")
      assert_equal [ @wallet.id ], observed.map(&:wallet_id), "first link committed after route revalidation, leaving a stale financial publication"
      assert_match(/SELECT.*"coinbase_accounts".*FOR UPDATE/, wait.to_s)
    end
  end

  test "a first link committed during the fetch causes refusal without cache or financial writes" do
    stub_source do
      worker, = start_mutation { create_first_link(validate: true).id }
      link_id = finish(worker)
      assert_equal @destination.id, AccountProvider.find(link_id).account_id
    end
    before = publication_state
    error = assert_raises(CoinbaseItem::Importer::IncompleteSnapshot) { publish }
    trace("writer-first refusal: #{error.class}: #{error.message}")
    assert_match(/linked source ownership changed/, error.message)
    assert_equal before, publication_state

    stub_source
    publish
    assert_equal 25, @original.reload.balance
    assert_equal 30, @destination.reload.balance
    assert_equal 30, @destination.holdings.sole.amount
  end

  test "unlink waits on the wallet before destroying the link or nullifying holdings" do
    stub_source
    observed, wait = publish_while_mutating { AccountProvider.find(@link.id).destroy! }

    assert_equal [ @link.id ], observed.map(&:link_id)
    assert_match(/SELECT.*"coinbase_accounts".*FOR UPDATE/, wait.to_s)
    refute AccountProvider.exists?(@link.id)
    assert_nil @original.holdings.sole.account_provider_id
    assert_equal 25, @original.reload.balance
  end

  [ true, false ].each do |validate|
    test "a native account repoint with validate #{validate} waits on the wallet before the captured account" do
      stub_source
      observed, wait = publish_while_mutating do
        link = AccountProvider.find(@link.id)
        link.account_id = @destination.id
        link.save!(validate:)
      end

      assert_equal [ @original.id ], observed.map(&:account_id)
      assert_match(/SELECT.*"coinbase_accounts".*FOR UPDATE/, wait.to_s)
      assert_equal @destination.id, @link.reload.account_id
      assert_equal 25, @original.reload.balance
      assert_empty @destination.holdings
    end
  end

  [ :old, :new ].each do |side|
    test "source repoint fences the #{side} Coinbase wallet even when that is the only locked row" do
      wallet = side == :old ? @wallet : @unlinked
      worker = wait = nil
      begin
        wallet.with_lock do
          worker, pid = start_mutation { AccountProvider.find(@link.id).update!(provider: @unlinked) }
          wait = wait_for_blocker(worker, pid)
        end
      ensure
        finish(worker)
      end
      assert_equal @unlinked.id, @link.reload.provider_id
      assert_match(/SELECT.*"coinbase_accounts".*FOR UPDATE/, wait.to_s)
    end
  end

  private
    def create_first_link(validate:)
      AccountProvider.new(account: @destination, provider: @unlinked).tap { |link| link.save!(validate:) }
    end

    def stub_source(&during_listing)
      rows = [ [ @wallet, "25" ], [ @unlinked, "30" ] ].map do |wallet, value|
        stub_page("/v2/accounts/#{wallet.account_id}/transactions", [])
        { "id" => wallet.account_id, "name" => wallet.name, "balance" => { "amount" => "1", "currency" => wallet.currency },
          "native_balance" => { "amount" => value, "currency" => "EUR" } }
      end
      stub_page("/v2/accounts", rows, &during_listing)
    end

    def stub_page(path, rows)
      stub_request(:get, "https://api.coinbase.com#{path}?limit=100").to_return do
        refute Account.lease_connection.transaction_open?, "Coinbase source HTTP ran inside the publication transaction"
        yield if block_given?
        { headers: { "Content-Type" => "application/json" }, body: { data: rows, pagination: { next_uri: nil } }.to_json }
      end
    end

    def publish(&after_revalidation)
      item = CoinbaseItem.find(@item.id)
      if after_revalidation
        # The importer has already revalidated the routes and has not written
        # its item snapshot or called the real financial publisher yet.
        upsert = item.method(:upsert_coinbase_snapshot!)
        item.define_singleton_method(:upsert_coinbase_snapshot!) do |payload|
          after_revalidation.call
          upsert.call(payload)
        end
      end
      item.import_latest_coinbase_data do |publications|
        publications.each do |wallet, account, route, mark|
          CoinbaseAccount::Processor.new(wallet).publish_prepared!(account, route, mark)
        end
      end
    end

    def publish_while_mutating(&mutation)
      worker = observed = wait = nil
      begin
        publish do
          worker, pid = start_mutation(&mutation)
          wait = wait_for_blocker(worker, pid)
          # On the broken first-link path the other connection has committed
          # here, so this read differs from the routes just revalidated.
          observed = CoinbaseAccount.uncached { CoinbaseAccount.publication_routes(@item) }
        end
      ensure
        result = finish(worker)
      end
      [ observed, wait, result ]
    end

    def publication_state
      [ @item.reload.attributes, @item.coinbase_accounts.reload.sort_by(&:id).map(&:attributes),
        *@accounts.map { |account| [ account.reload.attributes, *[ account.holdings, account.entries, account.balances ].map { |rows| rows.reload.map(&:attributes) } ] } ]
    end

    def start_mutation(&operation)
      ready = Queue.new
      worker = Thread.new do
        AccountProvider.connection_pool.with_connection do |connection|
          AccountProvider.transaction do
            connection.execute("SET LOCAL lock_timeout = '8s'")
            ready << connection.select_value("SELECT pg_backend_pid()")
            operation.call
          end
        end
      end
      pid = ready.pop(timeout: 5)
      assert pid, "writer did not obtain a PostgreSQL connection"
      assert_not_equal Account.lease_connection.select_value("SELECT pg_backend_pid()"), pid
      [ worker, pid ]
    rescue Exception
      worker&.kill&.join
      raise
    end

    def wait_for_blocker(worker, pid)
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
        if worker.join(0.01)
          trace("writer #{pid} committed before blocker #{blocker} released")
          return
        end
        flunk "no PostgreSQL blocker from #{blocker} to #{pid}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      end
    end

    def finish(worker)
      return unless worker
      assert worker.join(10), "writer did not finish after release"
      worker.value
    ensure
      worker&.kill&.join if worker&.alive?
    end

    def trace(message)
      warn message if ENV["TRACE_COINBASE_LINK_LOCKS"] == "1"
    end
end
