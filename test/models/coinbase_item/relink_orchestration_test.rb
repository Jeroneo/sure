require "test_helper"
require "openssl"

class CoinbaseItem::RelinkOrchestrationTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @family = families(:dylan_family)
    @accounts = []
    @item = CoinbaseItem.create!(family: @family, name: "Relink orchestration", api_key: "test", api_secret: OpenSSL::PKey::EC.generate("prime256v1").to_pem)
    @sync = @item.syncs.create!(status: :syncing)
    @roster = { "race-btc" => { "race-btc" => "BTC" }, "race-eth" => { "race-eth" => "ETH", "race-eth-2" => "ETH", "race-eth-legacy" => "ETH2" },
      "race-sol" => { "race-sol" => "SOL", "race-sol-2" => "SOL" } }
    @roster.each do |id, members|
      asset = members.fetch(id)
      wallet = @item.coinbase_accounts.create!(name: id, account_id: id, currency: asset, current_balance: 0)
      account = native_account(id)
      link = AccountProvider.create!(account: account, provider: wallet)
      @wallet, @original, @link = wallet, account, link if asset == "BTC"
    end
    @replacement = native_account("new BTC destination")
    listing("0")
    @item.import_latest_coinbase_data(admitted_roster: @roster)
  end

  teardown do
    @item&.destroy!
    @accounts&.reverse_each(&:destroy!)
  end

  test "a real relink after initial revalidation cannot redirect the admitted snapshot" do
    listing("1")
    target = @replacement.id
    link_id = @link.id
    backend = Account.connection_pool.with_connection { |conn| conn.select_value("SELECT pg_backend_pid()") }
    attempts = Queue.new
    original_writer = @item.method(:upsert_coinbase_snapshot!)
    @item.define_singleton_method(:upsert_coinbase_snapshot!) do |payload|
      Thread.new do
        Account.connection_pool.with_connection do |conn|
          begin
            AccountProvider.transaction do
              conn.execute("SET LOCAL lock_timeout = '350ms'")
              pid = conn.select_value("SELECT pg_backend_pid()")
              AccountProvider.find(link_id).update_attribute!(:account_id, target)
              attempts << [ pid, :committed ]
            end
          rescue ActiveRecord::LockWaitTimeout
            attempts << [ conn.select_value("SELECT pg_backend_pid()"), :serialized ]
          end
        end
      end.value
      original_writer.call(payload)
    end

    CoinbaseItem::Syncer.new(@item).perform_sync(@sync)
    pid, result = attempts.pop(true)
    refute_equal backend, pid
    assert_equal :serialized, result
    assert_equal @original.id, @link.reload.account_id
    assert_equal [ 1.to_d, 100.to_d ], @original.holdings.find_by!(date: Date.current).attributes.values_at("qty", "amount")
    assert_empty @replacement.holdings
    assert_empty @replacement.entries
    assert_equal 0.to_d, @replacement.reload.balance
    assert_not @sync.children.exists?(syncable: @replacement)

    # It was a valid real repoint, not a refused fixture or a permanently broken writer.
    @link.update_attribute!(:account_id, @replacement.id)
    assert_equal @replacement.id, @link.reload.account_id
  end

  private
    def native_account(name)
      Account.create!(family: @family, name: name, currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
        .tap { |account| @accounts << account }
    end

    def listing(btc_quantity)
      rows = @roster.values.reduce({}, :merge).map do |id, asset|
        row = { "id" => id, "name" => id, "balance" => { "amount" => id == "race-btc" ? btc_quantity : "0", "currency" => asset } }
        row["native_balance"] = { "amount" => "100", "currency" => "EUR" } if id == "race-btc"
        page("/v2/accounts/#{id}/transactions", [])
        row
      end
      page("/v2/accounts", rows)
    end

    def page(path, rows)
      stub_request(:get, "https://api.coinbase.com#{path}?limit=100").to_return(headers: { "Content-Type" => "application/json" },
        body: { data: rows, pagination: { next_uri: nil } }.to_json)
    end
end
