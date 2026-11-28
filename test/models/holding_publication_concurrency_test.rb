require "test_helper"
require "timeout"

class HoldingPublicationConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @family = Family.create!(name: "Holding publication race", currency: "EUR")
    @account = @family.accounts.create!(name: "Portfolio", currency: "EUR", balance: 60, accountable: Investment.new)
    @a = Security.create!(ticker: "PUBLICATION-RACE-A", offline: true)
    @b = Security.create!(ticker: "PUBLICATION-RACE-B", offline: true)
  end

  teardown do
    @release&.push(true)
    @publisher&.join(12) || @publisher&.kill&.join
    @editor&.join(12) || @editor&.kill&.join
    @account&.destroy!
    @coinbase_wallet&.destroy!
    @item&.destroy!
    @coinbase_item&.destroy!
    @a&.destroy!
    @b&.destroy!
    @family&.destroy!
  end

  test "a real remap waits after Trade Republic valuation resolves the old security" do
    observed = Time.current.utc.iso8601
    @item = @family.trade_republic_items.create!(name: "Remap race", phone_number: "+491****7890")
    provider = @item.trade_republic_accounts.create!(name: "Portfolio", currency: "EUR", kind: :portfolio,
      position_snapshot: { "version" => 1, "complete_observed_at" => observed, "all_positions_observed_at" => observed,
        "positions" => { @a.id => { "qty" => "2", "observed_at" => observed } } })
    link = AccountProvider.create!(account: @account, provider: provider)
    row = create_holding(account_provider: link, provider_security: @a)
    @a.prices.create!(date: Date.current, price: 40, currency: "EUR")
    @b.prices.create!(date: Date.current, price: 50, currency: "EUR")
    publisher = TradeRepublicAccount::BalanceMaterializer.new(@account)
    resolved = Queue.new
    release = @release = Queue.new
    publisher.singleton_class.define_method(:marked_position) do |position, id, currency|
      mark = super(position, id, currency)
      resolved << [ id, Holding.connection.select_value("SELECT pg_backend_pid()") ]
      release.pop(timeout: 10) || raise("publisher not released")
      mark
    end
    @publisher = on_connection { publisher.materialize_balances }
    identity, publisher_pid = resolved.pop(timeout: 10)
    assert_equal @a.id, identity

    editor_connection = Queue.new
    @editor = on_connection do |connection|
      editor_connection << connection.select_value("SELECT pg_backend_pid()")
      Holding.find(row.id).remap_security!(@b)
    end
    editor_pid = editor_connection.pop(timeout: 5)
    waited = waited_for?(publisher_pid, editor_pid, @editor)
    release << true
    finish(@publisher)
    finish(@editor)

    assert_equal [ [ row.id, @b.id, 2.to_d, 80.to_d, true ] ], holding_state
    assert waited, "remap must acquire the account before mutating holdings"
    assert_equal 80, @account.reload.balance

    TradeRepublicAccount::BalanceMaterializer.new(@account).materialize_balances
    assert_equal [ [ row.id, @b.id, 2.to_d, 100.to_d, true ] ], holding_state
    assert_equal [ @b.id ], provider.reload.position_snapshot.fetch("published_positions").keys
    assert_equal 100, @account.reload.balance
  end

  test "Coinbase link destruction waits for the account before nullifying holdings" do
    @coinbase_item = @family.coinbase_items.create!(name: "Unlink race", api_key: "k", api_secret: "s")
    @coinbase_wallet = @family.accounts.create!(name: "Coinbase wallet", currency: "EUR", balance: 60,
      accountable: Crypto.new(subtype: "exchange"))
    provider = @coinbase_item.coinbase_accounts.create!(name: "BTC", currency: "BTC", account_id: "unlink-race")
    link = AccountProvider.create!(account: @coinbase_wallet, provider: provider)
    assert @coinbase_wallet.exclusive_coinbase_crypto_wallet?
    row = @coinbase_wallet.holdings.create!(security: @a, date: Date.current, currency: "EUR", qty: 2,
      price: 30, amount: 60, account_provider: link)
    started = Queue.new
    waited = @coinbase_wallet.with_lock do
      publisher_pid = Account.connection.select_value("SELECT pg_backend_pid()")
      @editor = on_connection do |connection|
        started << connection.select_value("SELECT pg_backend_pid()")
        AccountProvider.find(link.id).destroy!
      end
      waiter = started.pop(timeout: 5)
      assert waiter, "unlink did not reach PostgreSQL"
      observed = waited_for?(publisher_pid, waiter, @editor)
      Holding.lock("FOR UPDATE NOWAIT").find(row.id) if observed
      observed
    end
    finish(@editor)
    assert_nil row.reload.account_provider_id
    assert waited, "Coinbase unlink ran past the account lock"
  end

  test "a manual basis committed after protection was read survives the real upsert conflict" do
    row = create_holding(cost_basis: 5, cost_basis_source: "calculated")
    @account.entries.create!(date: Date.current, name: "Buy", currency: "EUR", amount: 20,
      entryable: Trade.new(security: @a, qty: 2, price: 10, currency: "EUR"))
    @a.prices.create!(date: Date.current, currency: "EUR", price: 40)
    read = Queue.new
    release = @release = Queue.new
    materializer = Holding::Materializer.new(@account, strategy: :forward)
    materializer.singleton_class.define_method(:load_existing_holdings_map) do
      map = super()
      read << map.fetch([ row.account_id, row.security_id, row.date, row.currency ]).cost_basis_locked?
      release.pop(timeout: 10) || raise("manual basis did not commit")
      map
    end
    written = Queue.new
    @publisher = on_connection do
      queries = capture_sql_queries do
        @account.with_lock { materializer.materialize_holdings }
      end
      written << queries.grep(/INSERT INTO "holdings".*ON CONFLICT.*DO UPDATE/i)
    end
    assert_equal false, read.pop(timeout: 10)
    @editor = on_connection { Holding.find(row.id).set_manual_cost_basis!(77) }
    finish(@editor)
    assert_equal [ 77.to_d, "manual", true ], basis_state(row)
    release << true
    finish(@publisher)
    assert_not_empty written.pop(timeout: 5), "expected the INSERT ON CONFLICT update"
    assert_equal [ 77.to_d, "manual", true ], basis_state(row)
    assert_equal 80, row.amount
  end

  private
    def create_holding(**attributes)
      @account.holdings.create!(security: @a, date: Date.current, currency: "EUR", qty: 2, price: 30, amount: 60, **attributes)
    end

    def holding_state
      @account.holdings.where(date: Date.current).order(:id).pluck(:id, :security_id, :qty, :amount, :security_locked)
    end

    def basis_state(row)
      row.reload.attributes.values_at("cost_basis", "cost_basis_source", "cost_basis_locked")
    end

    def on_connection
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { |connection| yield connection }
      end
    end

    def finish(thread)
      assert thread.join(12), "worker did not finish"
      thread.value
    end

    def waited_for?(blocker, waiter, thread)
      connection = ActiveRecord::Base.connection
      Timeout.timeout(5) do
        loop do
          blocked = connection.uncached do
            connection.select_value("SELECT #{Integer(blocker)} = ANY(pg_blocking_pids(#{Integer(waiter)}))")
          end
          return true if blocked
          return false if thread.join(0.01)
        end
      end
    end
end
