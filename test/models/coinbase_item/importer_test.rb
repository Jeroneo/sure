# frozen_string_literal: true

require "test_helper"
require "openssl"
require "support/coinbase_roster_fixture"

class CoinbaseItem::ImporterTest < ActiveSupport::TestCase
  setup do
    @item = CoinbaseItem.create!(family: families(:dylan_family), name: "Coinbase", api_key: "key", api_secret: "secret")
    provider = Provider::Coinbase.new(api_key: "test-key", api_secret: OpenSSL::PKey::EC.generate("prime256v1").to_pem)
    @importer = CoinbaseItem::Importer.new(@item, coinbase_provider: provider)
  end

  test "persists an eighteen-decimal Coinbase asset balance after reload" do
    page("/v2/accounts", [ wallet("btc", "BTC", "0.000000000000000148") ])
    history("btc", [])

    @importer.import
    assert_equal BigDecimal("0.000000000000000148"), @item.coinbase_accounts.find_by!(account_id: "btc").current_balance
  end

  test "quantity columns preserve sixteen integer and eighteen fractional digits" do
    assert_quantity_precision CoinbaseAccount, "current_balance", nullable: true
    assert_quantity_precision Holding, "qty", nullable: false
    assert_quantity_precision Trade, "qty", nullable: true
  end

  test "updates linked BTC ETH and SOL from every relevant page without additional accounts or entries" do
    btc = link_wallet("btc", "BTC")
    eth = link_wallet("eth-staked", "ETH")
    sol = link_wallet("sol-staked", "SOL")
    staked_eth = wallet("eth-staked", "ETH", "0.3").merge("native_balance" => { "amount" => "500", "currency" => "EUR" })
    eth_funding = wallet("eth-base", "ETH", "0")
    eth2 = wallet("legacy-eth2", "ETH2", "0.1")
    sol_funding = wallet("sol-base", "SOL", "0")
    staked_sol = wallet("sol-staked", "SOL", "2")
    btc_source = wallet("btc", "BTC", "0.2")
    unrelated = Array.new(123) { |n| wallet("empty-#{n}", "OTHER", "0") }
    wallets = unrelated + [ staked_eth, eth_funding, eth2, sol_funding, staked_sol, btc_source ]
    page("/v2/accounts", wallets.first(100), next_uri: "/v2/accounts?starting_after=second")
    page("/v2/accounts", wallets.drop(100), query: "starting_after=second")

    eth_buy = transaction("eth-buy", "ETH", 1)
    eth_stake = transaction("stake", "ETH", 3, type: "staking_transfer")
    legacy_reward = transaction("reward", "ETH2", 2, type: "staking_reward")
    path = "/v2/accounts/eth-base/transactions"
    history("eth-base", [], next_uri: "#{path}?starting_after=second")
    page(path, [ eth_buy ], query: "starting_after=second")
    history("eth-staked", [ eth_stake ])
    history("legacy-eth2", [ legacy_reward ])
    history("sol-base", [ transaction("sol-buy", "SOL", 1) ])
    history("sol-staked", [ transaction("sol-reward", "SOL", 2, type: "staking_reward") ])
    history("btc", [ transaction("btc-buy", "BTC", 1) ])

    assert_no_difference [ "Account.count", "AccountProvider.count", "Entry.count", "CoinbaseAccount.count" ] do
      assert_equal({ success: true, accounts_imported: 3, accounts_failed: 0 }, @importer.import)
    end
    assert_equal wallets, @item.reload.raw_payload
    assert_equal BigDecimal("0.2"), btc.reload.current_balance
    assert_equal BigDecimal("0.4"), eth.reload.current_balance
    assert_equal BigDecimal("2"), sol.reload.current_balance
    assert_nil eth.raw_payload["native_balance"]
    payload = eth.raw_transactions_payload
    assert_equal "coinbase_v2_wallet_transactions", payload["history_scope"]
    assert_equal true, payload["transactions_complete"]
    assert_not payload.key?("history_complete")
    assert_equal [ staked_eth, eth_funding, eth2 ], payload["source_wallets"]
    assert_equal [
      eth_buy.merge("source_wallet_id" => "eth-base", "source_currency" => "ETH"),
      legacy_reward.merge("source_wallet_id" => "legacy-eth2", "source_currency" => "ETH2"),
      eth_stake.merge("source_wallet_id" => "eth-staked", "source_currency" => "ETH")
    ], payload["transactions"]
    assert_equal %w[sol-buy sol-reward], sol.raw_transactions_payload["transactions"].pluck("id")
    assert_requested :get, %r{\Ahttps://api\.coinbase\.com/v2/accounts/[^/]+/transactions\?}, times: 7
    assert_not_requested :get, %r{/(buys|sells|deposits|withdrawals)\?}
  end

  test "a governed three-asset first import rejects omitted and substituted ETH2 sources and pins the exact roster" do
    btc = link_wallet("btc", "BTC")
    eth = link_wallet("eth", "ETH")
    sol = link_wallet("sol", "SOL")
    roster = { "btc" => { "btc" => "BTC" }, "eth" => { "eth" => "ETH", "eth-funding" => "ETH", "eth2" => "ETH2" },
      "sol" => { "sol" => "SOL", "sol-funding" => "SOL" } }
    all = roster.values.reduce({}, :merge).map { |id, code| wallet(id, code, "0") }
    omitted = all.reject { |row| row["id"] == "eth2" }
    extra = wallet("unreviewed-eth", "ETH", "0")
    state = -> { [ @item.reload.attributes, btc.reload.attributes, eth.reload.attributes, sol.reload.attributes ] }

    [ omitted, omitted + [ extra ], all + [ extra ] ].each do |seen|
      page("/v2/accounts", seen)
      assert_no_changes state do
        assert_match(/roster/, assert_raises(CoinbaseItem::Importer::IncompleteSnapshot) { @importer.import(admitted_roster: roster) }.message)
      end
    end
    assert_not_requested :get, %r{/transactions}

    page("/v2/accounts", all.reverse)
    all.each { |row| history(row["id"], []) }
    @importer.import(admitted_roster: roster)
    [ btc, eth, sol ].each do |wallet|
      payload = wallet.reload.raw_transactions_payload
      assert_equal roster.fetch(wallet.account_id), payload.dig("admitted_source_roster_v1", "members")
    end

    @importer.import # Retained admission is sufficient; no new authority from the listing.
    [ omitted, all + [ extra ] ].each do |seen|
      page("/v2/accounts", seen)
      assert_no_changes state do
        assert_raises(CoinbaseItem::Importer::IncompleteSnapshot) { @importer.import }
      end
    end
    assert_no_changes state do
      assert_raises(CoinbaseItem::Importer::IncompleteSnapshot) do
        @importer.import(admitted_roster: roster.deep_merge("eth" => { "unreviewed-eth" => "ETH" }))
      end
    end
  end

  test "listing-based discovery reports observed scope, not a roster admission" do
    eth = link_wallet("eth", "ETH")
    page("/v2/accounts", [ wallet("eth", "ETH", "1") ])
    history("eth", [])
    @importer.import
    payload = eth.reload.raw_transactions_payload
    assert_equal true, payload["transactions_complete"]
    assert_nil payload["admitted_source_roster_v1"]
    assert_equal "observed_wallets", payload["roster_scope"]
  end

  test "cache-only publication checks accepted activity before writing and can stage a genuine append" do
    btc = link_wallet("btc", "BTC")
    fixture = CoinbaseRosterFixture.new(@item, primary: btc)
    first = transaction("first", "BTC", 1)
    second = transaction("second", "BTC", 2)
    wallets = fixture.listing([ wallet("btc", "BTC", "0.1").merge("native_balance" => money("11")) ])
    page("/v2/accounts", wallets)
    wallets.each { |source| history(source.fetch("id"), source.fetch("id") == "btc" ? [ first ] : []) }
    @importer.import(admitted_roster: fixture.roster)
    assert_equal 110.to_d, CoinbaseAccount::Processor.new(btc).process.basis

    next_wallets = wallets.map do |source|
      source.fetch("id") == "btc" ? wallet("btc", "BTC", "0.2").merge("native_balance" => money("22")) : source
    end
    page("/v2/accounts", next_wallets)
    history("btc", [ second ])
    account = btc.account
    financial = -> do
      [ account.reload.attributes, account.holdings.order(:id).map(&:attributes), account.balances.order(:id).map(&:attributes),
        account.entries.order(:id).includes(:entryable).map { |entry| [ entry.attributes, entry.entryable.attributes ] } ]
    end
    persisted = -> { [ @item.reload.attributes, @item.coinbase_accounts.order(:id).map(&:attributes), financial.call ] }

    queries = capture_sql_queries do
      assert_no_changes persisted do
        error = assert_raises(CoinbaseAccount::ActivityWriter::Conflict) { @importer.import }
        assert_match(/retain every accepted wallet transaction as completed/, error.message)
      end
    end
    assert_empty queries.grep(/\b(?:INSERT INTO|UPDATE|DELETE FROM) "coinbase_(?:items|accounts)"/)

    history("btc", [ first, second ])
    assert_no_changes financial do
      assert_equal({ success: true, accounts_imported: 3, accounts_failed: 0 }, @importer.import)
    end
    assert_equal next_wallets, @item.reload.raw_payload
    assert_equal 0.2.to_d, btc.reload.current_balance
    assert_equal %w[first second], btc.raw_transactions_payload.fetch("transactions").pluck("id")
    accepted = account.entries.find_by!(external_id: "coinbase_txn_first")
    assert_no_changes -> { [ accepted.reload.attributes, accepted.entryable.attributes ] } do
      assert_difference -> { account.entries.count }, 1 do
        assert_equal 110.to_d, CoinbaseAccount::Processor.new(btc).process.basis
      end
    end
  end

  test "paginates a needed buy supplement once, retaining only explicitly linked detail" do
    sol = link_wallet("sol", "SOL")
    page("/v2/accounts", [ wallet("sol", "SOL", "0.2") ])
    incomplete = transaction("purchase", "SOL", 1).merge("buy" => { "subtotal" => money("100") })
    transfer = transaction("funding", "SOL", 2, type: "receive")
    history("sol", [ incomplete, transfer ])
    path = "/v2/accounts/sol/buys"
    sample = incomplete.except("buy", "type").merge("fee" => money("2"))
    page(path, [ sample.merge("id" => "same-amount-no-link") ], next_uri: "#{path}?starting_after=second")
    detail = sample.merge("id" => "order", "transaction" => { "id" => "purchase" })
    page(path, [ detail ], query: "starting_after=second")

    2.times { @importer.import }
    payload = sol.reload.raw_transactions_payload
    events = CoinbaseAccount::ActivityHistory.new(payload, primary: "sol", asset: "SOL", currency: "EUR").events
    assert_equal %w[purchase funding], events.map(&:id)
    assert_equal [ 102.to_d, 2.to_d, "explicit" ], [ events.first.amount, events.first.fee, events.first.fee_status ]
    assert_equal [ detail.merge("source_wallet_id" => "sol", "source_currency" => "SOL") ], payload.fetch("buys")
    assert_requested :get, %r{/buys\?}, times: 2
    assert_not_requested :get, %r{/(sells|deposits|withdrawals)\?}
  end

  test "only an unsupported first supplemental page is optional and a broken continuation preserves cache" do
    sol = link_wallet("sol", "SOL")
    page("/v2/accounts", [ wallet("sol", "SOL", "0.1") ])
    weak = transaction("purchase", "SOL", 1).except("buy")
    history("sol", [ weak ])
    path = "/v2/accounts/sol/buys"
    stub_request(:get, "https://api.coinbase.com#{path}?limit=100").to_return(status: 403)
    2.times { @importer.import }
    old = sol.reload.attributes
    assert_equal "unavailable", sol.raw_transactions_payload.dig("settlement_detail_checks", "sol:buys", "state")
    assert_requested :get, "https://api.coinbase.com#{path}?limit=100", times: 1

    history("sol", [ weak, weak.merge("id" => "new") ])
    page(path, [], next_uri: "#{path}?starting_after=second")
    stub_request(:get, "https://api.coinbase.com#{path}?starting_after=second").to_return(status: 404)
    assert_raises(Provider::Coinbase::ApiError) { @importer.import }
    assert_equal old, sol.reload.attributes
  end

  test "keeps the same SOL link and history when coins are unstaked into the funding wallet" do
    sol = link_wallet("sol-staked", "SOL")
    history("sol-base", [ transaction("sol-buy", "SOL", 1) ])
    history("sol-staked", [])
    page("/v2/accounts", [ wallet("sol-staked", "SOL", "2"), wallet("sol-base", "SOL", "0") ])
    @importer.import

    history("sol-staked", [ transaction("unstake", "SOL", 2, type: "staking_transfer") ])
    page("/v2/accounts", [ wallet("sol-staked", "SOL", "0"), wallet("sol-base", "SOL", "2.1") ])
    assert_no_difference [ "Account.count", "AccountProvider.count", "Entry.count", "CoinbaseAccount.count" ] do
      @importer.import
    end
    assert_equal BigDecimal("2.1"), sol.reload.current_balance
    assert_equal "sol-staked", sol.account_id
    assert_equal %w[sol-buy unstake], sol.raw_transactions_payload["transactions"].pluck("id")
  end

  test "a later page failure or missing cached source leaves the persisted balance and complete cache untouched" do
    eth = link_wallet("eth-staked", "ETH")
    starting_wallets = [ wallet("eth-staked", "ETH", "0.3"), wallet("eth-base", "ETH", "0") ]
    page("/v2/accounts", starting_wallets)
    history("eth-staked", [])
    history("eth-base", [ transaction("eth-buy", "ETH", 1) ])
    @importer.import
    old_account = eth.reload.attributes
    old_item = @item.reload.raw_payload

    new_wallets = [ wallet("eth-staked", "ETH", "0.6").merge("name" => "New name"), starting_wallets.last ]
    page("/v2/accounts", new_wallets)
    history("eth-staked", [ transaction("reward", "ETH", 2, type: "staking_reward") ])
    path = "/v2/accounts/eth-base/transactions"
    history("eth-base", [], next_uri: "#{path}?starting_after=second")
    stub_request(:get, "https://api.coinbase.com#{path}?starting_after=second").to_return(status: 500)

    assert_raises(Provider::Coinbase::ApiError) { @importer.import }
    assert_equal old_account, eth.reload.attributes
    assert_equal old_item, @item.reload.raw_payload

    page("/v2/accounts", [ new_wallets.first ])
    assert_match(/missing previously imported/i, assert_raises(CoinbaseItem::Importer::IncompleteSnapshot) { @importer.import }.message)
    assert_equal old_account, eth.reload.attributes
  end

  test "refresh replaces source rows but preserves the local manual opening anchor" do
    sol = link_wallet("sol", "SOL", native_currency: "USD")
    key = CoinbaseAccount::BasisProjector::ANCHOR_KEY
    anchor = { "opening" => { "cutoff" => "2026-01-01T12:00:00Z", "quantity" => "1.0",
      "kind" => CoinbaseAccount::BasisProjector::ANCHOR_ORIGIN, "currency" => "USD", "source_wallets" => { "sol" => "SOL" },
      "source_events" => { "count" => 0, "sha256" => CoinbaseAccount::ActivityHistory.digest([]) } }, "origin_quantity" => "1.0" }
    sol.update!(raw_transactions_payload: { "transactions" => [], key => anchor })
    page("/v2/accounts", [ wallet("sol", "SOL", "1.1") ])
    history("sol", [ transaction("new-reward", "SOL", 2, type: "staking_reward") ])

    @importer.import
    refreshed = sol.reload.raw_transactions_payload
    assert_equal anchor, refreshed.fetch(key)
    assert_equal [ "new-reward" ], refreshed.fetch("transactions").pluck("id")
    assert_equal BigDecimal("1.1"), sol.current_balance
  end

  test "ambiguous ETH links refuse rather than assigning a funding wallet twice" do
    link_wallet("eth-staked", "ETH")
    link_wallet("eth-base", "ETH")
    page("/v2/accounts", [ wallet("eth-staked", "ETH", "1"), wallet("eth-base", "ETH", "0") ])

    assert_match(/ambiguous/i, assert_raises(CoinbaseItem::Importer::IncompleteSnapshot) { @importer.import }.message)
    assert_not_requested :get, %r{/transactions}
  end

  test "a snapshot save failure rolls back other snapshots and the item wallet list" do
    btc = link_wallet("btc", "BTC")
    link_wallet("eth", "ETH")
    old_item = @item.raw_payload
    invalid = wallet("eth", "ETH", "1").merge("name" => "")
    page("/v2/accounts", [ wallet("btc", "BTC", "1"), invalid ])
    history("btc", [ transaction("btc-buy", "BTC", 1) ])
    history("eth", [])

    assert_raises(ActiveRecord::RecordInvalid) { @importer.import }
    assert_equal old_item, @item.reload.raw_payload
    assert_equal 0, btc.reload.current_balance
    assert_nil btc.raw_transactions_payload
  end

  private

    def link_wallet(id, code, native_currency: "EUR")
      provider_account = @item.coinbase_accounts.create!(name: id, account_id: id, currency: code, current_balance: 0)
      account = Account.create!(family: @item.family, name: id, balance: 0, currency: native_currency,
        accountable: Crypto.create!(subtype: "exchange"))
      AccountProvider.create!(account: account, provider: provider_account)
      provider_account
    end

    def wallet(id, code, balance)
      { "id" => id, "name" => id, "type" => "wallet", "balance" => { "amount" => balance, "currency" => code },
        "currency" => { "code" => code, "name" => code, "type" => "crypto" } }
    end

    def transaction(id, code, day, type: "buy")
      row = { "id" => id, "type" => type, "status" => "completed", "created_at" => "2026-01-0#{day}T12:00:00Z",
        "amount" => { "amount" => "0.1", "currency" => code } }
      row["buy"] = { "subtotal" => money("10"), "total" => money("11") } if type == "buy"
      row
    end

    def money(amount)
      { "currency" => "EUR", "amount" => amount }
    end

    def history(id, data, next_uri: nil)
      page("/v2/accounts/#{id}/transactions", data, next_uri: next_uri)
    end

    def page(path, data, query: "limit=100", next_uri: nil)
      stub_request(:get, "https://api.coinbase.com#{path}?#{query}")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { data: data, pagination: { next_uri: next_uri } }.to_json)
    end

    def assert_quantity_precision(model, column_name, nullable:)
      column = model.columns_hash.fetch(column_name)
      assert_equal 34, column.precision
      assert_equal 18, column.scale
      assert_equal nullable, column.null
    end
end
