require "test_helper"
require "openssl"

class CoinbaseItem::OrchestrationTest < ActiveSupport::TestCase
  ROSTER = { "btc" => { "btc" => "BTC" }, "eth" => { "eth" => "ETH", "eth-base" => "ETH", "eth2" => "ETH2" },
    "sol" => { "sol" => "SOL", "sol-base" => "SOL" } }.freeze

  setup do
    key = OpenSSL::PKey::EC.generate("prime256v1").to_pem
    @item = CoinbaseItem.create!(family: families(:dylan_family), name: "Orchestration", api_key: "test", api_secret: key)
    @sync = @item.syncs.create!(status: :syncing)
    @wallets = ROSTER.values.reduce({}, :merge).map { |id, asset| wallet(id, asset, "0") }
    @linked = {}
  end

  test "an observed three-primary cache cannot publish holdings, activities or basis" do
    link_all
    wallets = @wallets.map { |row| row["id"] == "btc" ? wallet("btc", "BTC", "1", native: "100") : row }
    source(wallets, "btc" => [ buy("BTC", at: 1.day.ago) ])
    @item.import_latest_coinbase_data
    assert_equal "observed_wallets", @linked.fetch("btc").reload.raw_transactions_payload.fetch("roster_scope")

    assert_no_changes -> { financial_state } do
      assert_match(/admitted.*roster/i, assert_raises(StandardError) { perform }.message)
    end
    assert_no_changes -> { financial_state } do
      assert_match(/admitted.*roster/i, assert_raises(StandardError) { CoinbaseAccount::Processor.new(@linked.fetch("btc")).process }.message)
    end
  end

  test "explicit admission refuses a two-primary roster and an exact-size wrong composition" do
    link_all
    wrong = ROSTER.deep_dup
    wrong["eth"]["eth2"] = "ETH"
    wrong_wallets = @wallets.map { |row| row["id"] == "eth2" ? wallet("eth2", "ETH", "0") : row }
    source(wrong_wallets)
    assert_no_changes -> { financial_state } do
      assert_match(/roster/i, assert_raises(CoinbaseItem::Importer::IncompleteSnapshot) { @item.import_latest_coinbase_data(admitted_roster: wrong) }.message)
    end
    @linked.delete("sol").account_provider.destroy!
    source(@wallets)
    assert_no_changes -> { financial_state } do
      assert_match(/roster/i, assert_raises(CoinbaseItem::Importer::IncompleteSnapshot) do
        @item.import_latest_coinbase_data(admitted_roster: ROSTER.except("sol"))
      end.message)
    end
  end

  test "positive multi-source spot precedes locks and publishes the combined quantity" do
    admit
    source(with_eth, "eth" => [ buy("ETH", at: 1.day.ago) ])
    locked = false
    spot = endpoint("/v2/prices/ETH-EUR/spot").to_return do
      refute locked, "spot HTTP was called after a publication lock"
      assert_empty @linked.fetch("eth").account.holdings
      response("amount" => "40", "currency" => "EUR", "base" => "ETH")
    end
    observer = ->(*args) { locked ||= args.last.fetch(:sql).include?("FOR UPDATE") }
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { perform }

    assert_requested spot, times: 1
    account = @linked.fetch("eth").account.reload
    assert_equal [ 2.to_d, 40.to_d, 80.to_d ], account.holdings.find_by!(date: Date.current).attributes.values_at("qty", "price", "amount")
    assert_equal 80.to_d, account.balance
  end

  test "missing multi-source spot refuses before any item or financial lock or sibling publication" do
    admit
    source(with_eth, "eth" => [ buy("ETH", at: 1.day.ago) ])
    endpoint("/v2/prices/ETH-EUR/spot").to_return(status: 503)
    locks = []
    observer = ->(*args) do
      sql = args.last.fetch(:sql)
      locks << sql if sql.include?("FOR UPDATE")
    end
    assert_no_changes -> { financial_state } do
      ActiveSupport::Notifications.subscribed(observer, "sql.active_record") do
        assert_match(/valuation unavailable/i, assert_raises(StandardError) { perform }.message)
      end
    end
    assert_empty locks
  end

  test "the exact staged settlement evidence accompanies only its governed wallet" do
    admit
    charged_at = 1.day.ago
    dollars = ->(amount) { money(amount, "USD") }
    foreign = buy("ETH", at: charged_at).merge("native_amount" => dollars.call("11"),
      "buy" => { "subtotal" => dollars.call("10"), "total" => dollars.call("11"), "fee" => dollars.call("1") })
    listing = @wallets.map { |row| row["id"] == "eth" ? wallet("eth", "ETH", "1") : row }
    source(listing, "eth" => [ foreign ])
    security = Security.create!(ticker: "ETHEUR", exchange_operating_mic: "BNCX", name: "Ethereum")
    security.prices.create!(date: Date.current, currency: "EUR", price: 40, provisional: false)
    endpoint("/v2/prices/ETH-EUR/spot").to_raise("stored market mark should avoid spot")
    rate_request = exact_fx(charged_at.to_date)
    perform

    proof = { "source" => "frankfurter", "from_currency" => "USD", "to_currency" => "EUR", "date" => charged_at.to_date.iso8601, "rate" => "0.8" }
    assert_requested rate_request, times: 1
    assert_not_requested :get, "https://api.coinbase.com/v2/prices/ETH-EUR/spot"
    assert_equal [ proof ], @linked.fetch("eth").reload.raw_transactions_payload.fetch("verified_settlement_fx_v1")
    assert_empty @linked.fetch("btc").reload.raw_transactions_payload.fetch("verified_settlement_fx_v1")
    assert_equal [ 40.to_d, 8.8.to_d ], @linked.fetch("eth").account.holdings.find_by!(date: Date.current).attributes.values_at("price", "cost_basis")
  end

  test "a changed stored mark refuses the item snapshot and financial group atomically" do
    admit
    charged_at = 1.day.ago
    dollars = ->(amount) { money(amount, "USD") }
    foreign = buy("ETH", at: charged_at).merge("native_amount" => dollars.call("11"),
      "buy" => { "subtotal" => dollars.call("10"), "total" => dollars.call("11"), "fee" => dollars.call("1") })
    source(with_eth, "eth" => [ foreign ])
    security = Security.create!(ticker: "ETHEUR", exchange_operating_mic: "BNCX", name: "Ethereum")
    mark = security.prices.create!(date: Date.current, currency: "EUR", price: 40, provisional: false)
    rate_request = exact_fx(charged_at.to_date) { mark.update!(price: 41) }
    assert_no_changes -> { financial_state } do
      assert_match(/staged valuation inputs changed/i, assert_raises(CoinbaseAccount::ActivityWriter::Conflict) { perform }.message)
    end
    assert_requested rate_request, times: 1
    assert_equal 41.to_d, mark.reload.price
  end

  test "an exclusive fourth asset uses ordinary trades and holding and schedules a real child" do
    ada = link("ada", "ADA")
    row = buy("ADA", at: 1.day.ago)
    source([ wallet("ada", "ADA", "1", native: "25") ], "ada" => [ row ])
    perform

    account = ada.account.reload
    assert_equal 25.to_d, account.balance
    assert_equal [ 1.to_d, 25.to_d ], account.holdings.find_by!(date: Date.current).attributes.values_at("qty", "amount")
    trade = account.entries.find_by!(external_id: "coinbase_txn_buy").entryable
    assert_equal "Buy", trade.investment_activity_label
    refute trade.extra.dig("coinbase", "cashless_wallet")
    refute account.exclusive_coinbase_crypto_wallet?
    assert @sync.children.exists?(syncable: account)
    assert_raises(CoinbaseAccount::ActivityWriter::Conflict) do
      CoinbaseAccount::Processor.new(ada).process(current_holding_id: account.holdings.first.id)
    end
  end

  test "a mixed fourth asset does not publish or schedule its finances" do
    ada = link("ada", "ADA")
    ada.account.update!(plaid_account: plaid_accounts(:one))
    source([ wallet("ada", "ADA", "1", native: "25") ], "ada" => [ buy("ADA", at: 1.day.ago) ])
    account = ada.account
    assert_no_changes -> { account_state(account) } do
      perform
    end
    refute @sync.children.exists?(syncable: account)
  end

  test "fetched_at preserves a fractional source event earlier in the same second" do
    instant = Time.iso8601("2026-11-27T12:00:00.825740Z")
    travel_to instant, with_usec: true do
      admit
      received = buy("SOL", at: instant - 0.1.seconds).except("buy").merge("type" => "receive")
      source(@wallets.map { |row| row["id"] == "sol" ? wallet("sol", "SOL", "1") : row }, "sol" => [ received ])
      endpoint("/v2/prices/SOL-EUR/spot").to_return(response("amount" => "50", "base" => "SOL", "currency" => "EUR"))
      perform
      wallet = @linked.fetch("sol").reload
      fetched_at = wallet.raw_transactions_payload.fetch("fetched_at")
      assert_match(/\.\d{6,}(?:Z|[+-]\d{2}:\d{2})\z/, fetched_at)
      assert_equal instant, Time.iso8601(fetched_at)
      holding = wallet.account.holdings.find_by!(date: Date.current)
      holding.set_manual_cost_basis!(47.78)
      preview = CoinbaseAccount::Processor.new(wallet).preview_manual_basis_anchor(current_holding_id: holding.id)
      assert_equal instant, Time.iso8601(preview.fetch("cutoff"))
      assert_equal 1, preview.dig("source_events", "count")
    end
  end

  private
    def perform
      CoinbaseItem::Syncer.new(@item).perform_sync(@sync)
    end

    def link_all
      link("btc", "BTC")
      link("eth", "ETH")
      link("sol", "SOL")
    end

    def admit
      link_all
      source(@wallets)
      @item.import_latest_coinbase_data(admitted_roster: ROSTER)
    end

    def link(id, asset)
      provider = @item.coinbase_accounts.create!(account_id: id, currency: asset, name: asset, current_balance: 0)
      account = Account.create!(family: @item.family, name: asset, currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
      AccountProvider.create!(provider: provider, account: account)
      @linked[id] = provider
    end

    def with_eth
      @wallets.map do |row|
        case row.fetch("id")
        when "eth" then wallet("eth", "ETH", "1", native: "999")
        when "eth-base" then wallet("eth-base", "ETH", "1")
        else row
        end
      end
    end

    def wallet(id, asset, qty, native: nil)
      row = { "id" => id, "name" => id, "type" => "wallet", "balance" => money(qty, asset), "currency" => { "code" => asset, "type" => "crypto" } }
      row["native_balance"] = money(native, "EUR") if native
      row
    end

    def money(amount, currency) = { "amount" => amount, "currency" => currency }

    def buy(asset, at:)
      { "id" => "buy", "status" => "completed", "type" => "buy", "created_at" => at.iso8601(6),
        "amount" => money("1", asset), "native_amount" => money("11", "EUR"),
        "buy" => { "subtotal" => money("10", "EUR"), "total" => money("11", "EUR"), "fee" => money("1", "EUR") } }
    end

    def source(wallets, rows = {})
      endpoint("/v2/accounts?limit=100").to_return(response(wallets))
      wallets.each do |row|
        id = row.fetch("id")
        endpoint("/v2/accounts/#{id}/transactions?limit=100").to_return(response(rows.fetch(id, [])))
      end
    end

    def exact_fx(date, &mutation)
      ExchangeRate.stubs(:provider).returns(Provider::Frankfurter.new)
      stub_request(:get, "https://api.frankfurter.dev/v2/rates?base=USD&quotes=EUR&from=#{date}&to=#{date}").to_return do
        mutation&.call
        { body: [ { date: date.iso8601, base: "USD", quote: "EUR", rate: 0.8 } ].to_json }
      end
    end

    def endpoint(path) = stub_request(:get, "https://api.coinbase.com#{path}")

    def response(payload)
      { headers: { "Content-Type" => "application/json" }, body: { data: payload, pagination: { next_uri: nil } }.to_json }
    end

    def account_state(account)
      [ account.reload.attributes, account.entries.order(:id).map(&:attributes), account.holdings.order(:id).map(&:attributes) ]
    end

    def financial_state
      [ @item.reload.attributes, @item.coinbase_accounts.order(:id).map(&:attributes),
        @linked.values.map { |provider| account_state(provider.reload.account) }, @sync.children.ids ]
    end
end
