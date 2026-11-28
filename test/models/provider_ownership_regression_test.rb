require "test_helper"
require "timeout"

class ProviderOwnershipRegressionTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  %i[coinbase trade_republic].each do |connector|
    test "#{connector} refuses a manual holding at the import key and replays its own row" do
      wallet, security, provider, process = connected_processor(connector)
      manual = holding(wallet, security, Date.current, "EUR", price: 11, amount: 55, cost_basis_source: "manual",
        cost_basis_locked: true, security_locked: true)
      original = manual.attributes
      account_before = wallet.reload.attributes

      refusal = begin
        process.call
        DebugLogEntry.where(provider_key: "trade_republic", level: "error").order(:created_at).last&.message
      rescue => error
        error
      end
      assert_equal [ original ], wallet.holdings.reload.map(&:attributes)
      assert_equal account_before, wallet.reload.attributes
      if connector == :coinbase
        assert_instance_of Account::ProviderImportAdapter::HoldingOwnershipCollision, refusal
      else
        # The mixed TR processor catches per-position errors and reports them.
        assert_match(/holding ownership collision/i, refusal)
      end

      manual.destroy!
      process.call
      owned = wallet.holdings.sole
      assert_equal [ provider.account_provider.id, 2.to_d, 30.to_d ], [ owned.account_provider_id, owned.qty, owned.price ]
      if connector == :coinbase
        provider.update!(current_balance: 3, raw_payload: { "native_balance" => { "amount" => "120", "currency" => "EUR" } })
      else
        provider.update!(raw_positions_payload: [ provider.raw_positions_payload.first.merge("quantity" => "3", "price" => "40") ])
      end
      process.call
      assert_equal [ owned.id, provider.account_provider.id, 3.to_d, 40.to_d ],
        wallet.holdings.reload.map { |row| [ row.id, row.account_provider_id, row.qty, row.price ] }.sole
    end

    test "#{connector} scheduled child preserves manual history before upsert and cross-currency cleanup" do
      # Fourth-asset Coinbase wallets retain the ordinary materializer. Governed
      # BTC/ETH/SOL refuse mixed/manual activity, as the separate control proves.
      wallet, security, provider, process = connected_processor(connector, coinbase_asset: "ADA")
      process.call
      current = wallet.holdings.sole
      historical = Date.current - 2
      chart_date = historical - 1
      account_entry(wallet, chart_date)
      [ chart_date, historical, historical + 1 ].each do |date|
        security.prices.create!(date: date, currency: "EUR", price: 99)
      end
      holding(wallet, security, historical, "USD", account_provider_id: provider.account_provider.id)
      ExchangeRate.create!(date: historical, from_currency: "USD", to_currency: "EUR", rate: "0.5")
      # The importer is stubbed below, so supply FX for retained GBP history too.
      ExchangeRate.create!(date: historical, from_currency: "GBP", to_currency: "EUR", rate: "1.2")
      rows = [
        holding(wallet, security, historical, "EUR", cost_basis_source: "manual", cost_basis_locked: true),
        holding(wallet, security, historical, "GBP", security_locked: true),
        holding(wallet, security, historical + 1, "EUR", cost_basis_source: "manual"),
        holding(wallet, security, historical + 1, "GBP", external_id: "retained-source", provider_security: security),
        holding(wallet, security, Date.current, "USD", security_locked: true)
      ]
      shadowed_calculation = holding(wallet, security, historical, "CAD", cost_basis_source: "calculated")
      unshadowed_calculation = holding(wallet, security, chart_date, "EUR", cost_basis_source: "calculated")
      before = rows.map(&:attributes)

      Account::MarketDataImporter.any_instance.stubs(:import_all)
      item = connector == :coinbase ? provider.coinbase_item : provider.trade_republic_item
      parent = item.syncs.create!
      options = connector == :coinbase ? { account_ids: [ wallet.id ] } : {}
      if connector == :coinbase
        routes = CoinbaseAccount.publication_routes(item)
        scheduled = CoinbaseItem::Syncer.new(item).send(:schedule_published_accounts, routes, parent)
        assert_equal [ wallet.id ], scheduled
      else
        assert item.schedule_account_syncs(parent_sync: parent, **options).all? { |result| result[:success] }
      end
      child = parent.children.sole
      assert_equal wallet.id, child.syncable_id
      SyncJob.perform_now(child)

      assert_predicate child.reload, :completed?, child.error
      assert_equal before, rows.map { |row| Holding.find_by(id: row.id)&.attributes }
      assert_equal current.attributes, current.reload.attributes
      assert_not Holding.exists?(shadowed_calculation.id)
      assert_equal 99, unshadowed_calculation.reload.price
      assert wallet.balances.exists?(date: chart_date)
      assert_equal 30, wallet.balances.find_by!(date: historical).end_non_cash_balance
    end
  end

  test "governed Coinbase child refuses mixed manual activity without changing financial history" do
    wallet, security, provider, process = connected_processor(:coinbase)
    process.call
    date = Date.current - 2
    account_entry(wallet, date - 1)
    holding(wallet, security, date, "EUR", cost_basis_source: "manual", cost_basis_locked: true)
    holding(wallet, security, date, "GBP", security_locked: true)
    holding(wallet, security, date, "CAD", cost_basis_source: "calculated")
    before = financial_snapshot(wallet)
    ledger = wallet.entries.includes(:entryable).map { |entry| [ entry.attributes, entry.entryable.attributes ] }
    source_before = provider.reload.attributes
    Account::MarketDataImporter.any_instance.expects(:import_all).never
    ExchangeRate.expects(:provider).never
    parent = provider.coinbase_item.syncs.create!
    assert provider.coinbase_item.schedule_account_syncs(parent_sync: parent, account_ids: [ wallet.id ]).all? { |result| result[:success] }

    child = parent.children.sole
    SyncJob.perform_now(child)

    assert_predicate child.reload, :failed?
    assert_match(/mixed\/manual/, child.error)
    assert_equal before, financial_snapshot(wallet)
    assert_equal ledger, wallet.entries.includes(:entryable).map { |entry| [ entry.attributes, entry.entryable.attributes ] }
    assert_equal source_before, provider.reload.attributes
  end

  test "ordinary account child retains dated Trade Republic snapshots after link destruction with no trades" do
    wallet = families(:dylan_family).accounts.create!(name: "Detached portfolio", currency: "EUR", balance: 60,
      accountable: Investment.new)
    provider = trade_republic_accounts(:main_account)
    link = AccountProvider.create!(account: wallet, provider: provider)
    security = Security.create!(ticker: "DETACHED-PORTFOLIO", offline: true)
    historical = Date.current - 4
    account_entry(wallet, historical - 1)
    snapshots = [
      holding(wallet, security, historical, "EUR", account_provider: link, cost_basis_source: "provider",
        external_id: "trade_republic_position_observed_#{historical}"),
      holding(wallet, security, historical + 1, "EUR", account_provider: link, cost_basis_locked: true,
        security_locked: true, cost_basis_source: "manual"),
      holding(wallet, security, historical + 2, "EUR", account_provider: link, cost_basis: nil),
      holding(wallet, security, historical + 3, "EUR", cost_basis_source: "manual", cost_basis_locked: true)
    ]
    unrelated = holding(wallet, Security.create!(ticker: "UNRELATED-STALE", offline: true), historical, "EUR",
      cost_basis_source: "manual", cost_basis_locked: true)
    values = %w[id security_id date currency price amount qty cost_basis cost_basis_source cost_basis_locked security_locked]
    expected = snapshots.map { |row| row.attributes.values_at(*values) }

    link.destroy!
    assert_empty wallet.reload.trades
    assert_empty wallet.holdings.where.not(account_provider_id: nil)
    Account::MarketDataImporter.any_instance.stubs(:import_all)
    parent = wallet.family.syncs.create!
    child = wallet.sync_later(parent_sync: parent)
    SyncJob.perform_now(child)

    assert_predicate child.reload, :completed?, child.error
    assert_equal expected, snapshots.map { |row| Holding.find_by(id: row.id)&.attributes&.values_at(*values) }
    assert_equal [ 60.to_d ] * 4, wallet.balances.where(date: historical..(historical + 3)).order(:date).pluck(:end_non_cash_balance)
    refute Holding.exists?(unrelated.id)
  end

  test "market updates still reprice locked cost basis in manual and unrelated provider wallets" do
    [ false, true ].each do |linked|
      wallet = families(:dylan_family).accounts.create!(name: "Regular valuation", currency: "EUR", balance: 120,
        accountable: Investment.new)
      AccountProvider.create!(account: wallet, provider: plaid_accounts(:one)) if linked
      security = Security.create!(ticker: linked ? "FUND" : "GOLD", offline: true)
      date = Date.yesterday
      wallet.entries.create!(name: "Buy", date: date, currency: "EUR", amount: 20,
        entryable: Trade.new(security: security, qty: 2, price: 10, currency: "EUR"))
      security.prices.create!(date: date, currency: "EUR", price: 60)
      security.prices.create!(date: Date.current, currency: "EUR", price: 60)
      row = holding(wallet, security, date, "EUR", cost_basis_source: "manual", cost_basis_locked: true)
      row.update!(qty: 2)
      holding(wallet, security, Date.current, "EUR", qty: 2) if linked
      Account::MarketDataImporter.any_instance.stubs(:import_all)
      SyncJob.perform_now(wallet.sync_later)
      assert_equal [ 2.to_d, 60.to_d, 120.to_d, 7.to_d, true ],
        row.reload.attributes.values_at("qty", "price", "amount", "cost_basis", "cost_basis_locked")
    end
  end

  test "generic financial publication does not fetch an uncached FX rate under its account lock" do
    wallet = families(:dylan_family).accounts.create!(name: "FX valuation", currency: "EUR", balance: 120,
      accountable: Investment.new)
    security = Security.create!(ticker: "FX-PUBLICATION", offline: true)
    wallet.entries.create!(name: "Buy", date: Date.yesterday, currency: "EUR", amount: 20,
      entryable: Trade.new(security: security, qty: 2, price: 10, currency: "EUR"))
    security.prices.create!(date: Date.current, currency: "CHF", price: 60)
    ExchangeRate.where(from_currency: "CHF", to_currency: "EUR").delete_all
    ExchangeRate.expects(:provider).never
    Account::MarketDataImporter.any_instance.expects(:import_all).twice
    before = financial_snapshot(wallet)

    sync = wallet.sync_later
    SyncJob.perform_now(sync)
    assert_predicate sync.reload, :failed?
    assert_equal "Missing cached FX rate for CHF/EUR on #{Date.current}", sync.error
    assert_equal before, financial_snapshot(wallet)

    ExchangeRate.create!(date: Date.yesterday, from_currency: "CHF", to_currency: "EUR", rate: "0.8")
    retry_sync = wallet.sync_later
    SyncJob.perform_now(retry_sync)
    assert_predicate retry_sync.reload, :completed?, retry_sync.error
    assert_equal 96, wallet.holdings.find_by!(date: Date.current, security: security).amount
    assert_equal 96, wallet.balances.find_by!(date: Date.current).end_non_cash_balance
  end

  test "an FX miss in balance calculation rolls back earlier holding writes" do
    wallet = families(:dylan_family).accounts.create!(name: "FX rollback", currency: "EUR", balance: 120,
      accountable: Investment.new)
    security = Security.create!(ticker: "FX-ROLLBACK", offline: true)
    date = Date.yesterday
    wallet.entries.create!(name: "Buy", date: date, currency: "EUR", amount: 20,
      entryable: Trade.new(security: security, qty: 2, price: 10, currency: "EUR"))
    wallet.entries.create!(name: "Foreign cash", date: date, currency: "CHF", amount: -5, entryable: Transaction.new)
    holding(wallet, security, date, "EUR")
    wallet.balances.create!(date: date, currency: "EUR", balance: 120, cash_balance: 10)
    ExchangeRate.where(from_currency: "CHF", to_currency: "EUR").delete_all
    ExchangeRate.expects(:provider).never
    before = financial_snapshot(wallet)

    # A caller may handle the refusal and still commit its own transaction.
    Account.transaction(requires_new: true) do
      queries = capture_sql_queries do
        assert_raises ExchangeRate::Provided::MissingCachedRate do
          Balance::Materializer.new(wallet, strategy: :forward).materialize_balances
        end
      end
      assert queries.any? { |sql| sql.start_with?('INSERT INTO "holdings"') }, "expected a holding write before the FX refusal"
    end
    assert_equal before, financial_snapshot(wallet)
  end

  private
    def financial_snapshot(wallet)
      [ wallet.reload.attributes, wallet.holdings.order(:id).map(&:attributes), wallet.balances.order(:id).map(&:attributes) ]
    end

    def connected_processor(connector, coinbase_asset: "BTC")
      family = families(:dylan_family)
      if connector == :coinbase
        wallet = family.accounts.create!(name: "CB Ownership", currency: "EUR", balance: 60,
          accountable: Crypto.new(subtype: "exchange"))
        security = Security.create!(ticker: "#{coinbase_asset}EUR", exchange_operating_mic: "BNCX", offline: true)
        item = family.coinbase_items.create!(name: "CB Ownership", api_key: "fixture-key", api_secret: "fixture-secret")
        provider = item.coinbase_accounts.create!(name: coinbase_asset, account_id: "ownership-btc", currency: coinbase_asset, current_balance: 2,
          raw_payload: { "native_balance" => { "amount" => "60", "currency" => "EUR" } })
        AccountProvider.create!(account: wallet, provider: provider)
        admit_coinbase_sources(item, provider) if coinbase_asset == "BTC"
        [ wallet, security, provider, -> { CoinbaseAccount::HoldingsProcessor.new(provider.reload).process } ]
      else
        wallet = family.accounts.create!(name: "Mixed TR Ownership", currency: "EUR", balance: 60,
          accountable: Investment.new)
        security = Security.create!(ticker: "US0378331005", offline: true)
        provider = trade_republic_accounts(:main_account)
        provider.update!(raw_positions_payload: [ { "isin" => security.ticker, "name" => "Apple", "quantity" => "2", "price" => "30",
          "price_currency" => "EUR", "price_observed_at" => 1.hour.ago.iso8601, "price_source" => "ticker" } ])
        AccountProvider.create!(account: wallet, provider: provider)
        AccountProvider.create!(account: wallet, provider: plaid_accounts(:one))
        [ wallet, security, provider, -> { TradeRepublicAccount::HoldingsProcessor.new(provider.reload).process } ]
      end
    end

    def admit_coinbase_sources(item, btc)
      roster = { btc.account_id => { btc.account_id => "BTC" },
        "eth" => { "eth" => "ETH", "eth-base" => "ETH", "eth-staked" => "ETH2" }, "sol" => { "sol" => "SOL", "sol-base" => "SOL" } }
      %w[eth sol].each do |id|
        asset = roster.fetch(id).fetch(id)
        wallet = item.family.accounts.create!(name: asset, currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
        provider = item.coinbase_accounts.create!(name: asset, account_id: id, currency: asset)
        AccountProvider.create!(account: wallet, provider: provider)
      end
      wallets = roster.values.reduce({}, :merge).map do |id, asset|
        btc_source = id == btc.account_id
        row = { "id" => id, "balance" => { "amount" => btc_source ? "2" : "0", "currency" => asset } }
        btc_source ? row.merge(btc.raw_payload) : row
      end
      broker = stub(get_accounts: wallets, get_transactions: [])
      item.stubs(:coinbase_provider).returns(broker)
      item.import_latest_coinbase_data(admitted_roster: roster)
    end

    def holding(wallet, security, date, currency, **attributes)
      wallet.holdings.create!(security: security, date: date, currency: currency, **{
        qty: 5, price: 12, amount: 60, cost_basis: 7
      }.merge(attributes))
    end

    def account_entry(wallet, date)
      wallet.entries.create!(name: "History starts here", date: date, amount: -60, currency: "EUR", entryable: Transaction.new)
    end
end

class ProviderUnlinkHistoryRegressionTest < ActionDispatch::IntegrationTest
  test "a normal account child keeps the Trade Republic history after web unlink" do
    user = users(:family_admin)
    family = user.family
    wallet = family.accounts.create!(name: "Web unlink history", currency: "EUR", balance: 80, accountable: Investment.new)
    provider = trade_republic_accounts(:main_account)
    link = AccountProvider.create!(account: wallet, provider: provider)
    security = Security.create!(ticker: "WEB-UNLINK-HISTORY", offline: true)
    date = Date.yesterday
    wallet.entries.create!(name: "Opening", date: date - 1, amount: 0, currency: "EUR", entryable: Valuation.new)
    row = wallet.holdings.create!(security: security, date: date, currency: "EUR", account_provider: link, qty: 2,
      price: 40, amount: 80, cost_basis: 25, cost_basis_source: "manual", cost_basis_locked: true, security_locked: true)
    shadow = wallet.holdings.create!(security: security, date: date, currency: "USD", qty: 2,
      price: 45, amount: 90, cost_basis: 35, cost_basis_source: "manual", cost_basis_locked: true)
    ExchangeRate.create!(date: date, from_currency: "USD", to_currency: "EUR", rate: 0.9)
    before = [ row, shadow ].map { |snapshot| snapshot.attributes.except("account_provider_id") }

    sign_in user
    delete unlink_account_path(wallet)
    assert_redirected_to accounts_path
    assert_not AccountProvider.exists?(link.id)
    assert_nil row.reload.account_provider_id
    Account::MarketDataImporter.any_instance.expects(:import_all)
    child = wallet.sync_later(parent_sync: family.syncs.create!)
    SyncJob.perform_now(child)

    assert_predicate child.reload, :completed?, child.error
    assert_equal before, [ row, shadow ].map { |snapshot| Holding.find_by(id: snapshot.id)&.attributes&.except("account_provider_id") }
    assert_equal 80, wallet.balances.find_by!(date: date).end_non_cash_balance
    assert_equal [ row.id ], Holding::CurrentForInvestmentAccounts.new([ wallet.id ]).relation.pluck(:id)
  end
end

class ProviderOwnershipCommitRegressionTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  test "generic sync cannot publish after a Trade Republic link commits during market IO" do
    family = Family.create!(name: "TR ownership commit", currency: "EUR")
    wallet = family.accounts.create!(name: "Initially manual", currency: "EUR", balance: 73, cash_balance: 11,
      accountable: Investment.new)
    item = family.trade_republic_items.create!(name: "Race", phone_number: "+491234567890")
    provider = item.trade_republic_accounts.create!(name: "Portfolio", currency: "EUR", kind: :portfolio)
    security = Security.create!(ticker: "OWNERSHIP-RACE", offline: true)
    date = Date.yesterday
    wallet.entries.create!(name: "Old cash anchor", date: date, amount: 30, currency: "EUR", entryable: Valuation.new)
    wallet.holdings.create!(security: security, date: date, currency: "EUR", qty: 2, price: 31, amount: 62,
      cost_basis: 10, cost_basis_locked: true, security_locked: true)
    wallet.balances.create!(date: date, currency: "EUR", balance: 73, cash_balance: 11)
    sync = wallet.sync_later
    before = snapshot(wallet)

    market_entered = Queue.new
    market_release = Queue.new
    importer = Object.new
    importer.define_singleton_method(:import_all) do
      market_entered << true
      market_release.pop(timeout: 10) || raise("link did not commit during market I/O")
    end
    Account::MarketDataImporter.expects(:new).with(wallet).returns(importer)
    worker = Thread.new { ActiveRecord::Base.connection_pool.with_connection { SyncJob.perform_now(Sync.find(sync.id)) } }
    assert market_entered.pop(timeout: 10), "ordinary sync did not reach market I/O"
    Account.transaction do
      Account.connection.execute("SET LOCAL lock_timeout = '3s'")
      AccountProvider.create!(account: wallet, provider: provider)
    end
    assert provider.reload.positions_valued?
    market_release << true
    assert worker.join(15), "ordinary sync did not finish after link commit"
    worker.value

    assert_equal before, snapshot(wallet)
    assert_predicate sync.reload, :failed?
    assert_match(/Trade Republic ownership changed/, sync.error)
  ensure
    market_release << true if market_release
    worker&.join(15) || worker&.kill&.join(5)
    wallet&.destroy!
    item&.destroy!
    security&.destroy!
    family&.destroy!
  end

  test "a Trade Republic link update waits on the publication account even without validation" do
    family = Family.create!(name: "TR link admission", currency: "EUR")
    wallet = family.accounts.create!(name: "Existing link", currency: "EUR", balance: 73, accountable: Investment.new)
    item = family.trade_republic_items.create!(name: "Race", phone_number: "+491234567890")
    cash = item.trade_republic_accounts.create!(name: "Cash", currency: "EUR", kind: :cash)
    portfolio = item.trade_republic_accounts.create!(name: "Portfolio", currency: "EUR", kind: :portfolio)
    link = AccountProvider.create!(account: wallet, provider: cash)
    pid = Queue.new
    worker = nil
    waited = wallet.with_lock do
      publisher = Account.connection
      publisher_pid = publisher.select_value("SELECT pg_backend_pid()")
      worker = Thread.new do
        AccountProvider.connection_pool.with_connection do |connection|
          AccountProvider.transaction do
            connection.execute("SET LOCAL lock_timeout = '10s'")
            pid << connection.select_value("SELECT pg_backend_pid()")
            AccountProvider.find(link.id).update_attribute!(:provider, portfolio)
          end
        end
      end
      worker_pid = pid.pop(timeout: 5)
      assert worker_pid, "link writer did not start"
      Timeout.timeout(5) do
        loop do
          break true if publisher.uncached {
            publisher.select_value("SELECT #{Integer(publisher_pid)} = ANY(pg_blocking_pids(#{Integer(worker_pid)}))")
          }
          break false if worker.join(0.01)
        end
      end
    end

    assert worker.join(10), "link writer did not finish after account lock released"
    assert_equal portfolio.id, link.reload.provider_id
    assert waited, "link was repointed without waiting for the account publication lock"
  ensure
    worker&.join(10) || worker&.kill&.join(5)
    wallet&.destroy!
    item&.destroy!
    family&.destroy!
  end

  private
    def snapshot(wallet)
      [ wallet.reload.attributes, wallet.holdings.order(:id).map(&:attributes), wallet.balances.order(:id).map(&:attributes) ]
    end
end
