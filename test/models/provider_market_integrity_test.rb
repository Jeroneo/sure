require "test_helper"
require "timeout"
require_relative "../support/coinbase_roster_fixture"

class ProviderMarketIntegrityTest < ActiveSupport::TestCase
  test "normal anchored Coinbase sync refuses a cold settlement rate with a false base, then accepts the genuine pair" do
    opening_at = Time.utc(2026, 11, 27, 18)
    travel_to opening_at do
      @item = CoinbaseItem.create!(family: families(:dylan_family), name: "Cold FX wallet", api_key: "k", api_secret: "s")
      @wallet = @item.coinbase_accounts.create!(name: "SOL", account_id: "cold_fx_sol", currency: "SOL", current_balance: 1,
        raw_payload: { "native_balance" => money("100") })
      @account = Account.create!(family: @item.family, name: "Cold FX account", currency: "EUR", balance: 0,
        accountable: Crypto.new(subtype: "exchange"))
      AccountProvider.create!(account: @account, provider: @wallet)
      fixture = CoinbaseRosterFixture.new(@item, primary: @wallet, sibling_status: :disabled)
      security = Security.find_or_create_by!(ticker: "SOLEUR", exchange_operating_mic: "BNCX")
      security.prices.create!(date: Date.current, price: 100, currency: "EUR", provisional: false)
      opening = activity("opening", "receive", "1", opening_at - 1.day).merge("native_amount" => money("8.74"))
      wallet_snapshot = { "id" => @wallet.account_id, "name" => "SOL", "balance" => money("1", "SOL") }
      fixture.cache!(@wallet, listing: fixture.listing([ wallet_snapshot ]), rows: [ opening.merge(
        "source_wallet_id" => @wallet.account_id, "source_currency" => "SOL") ])
      processor = CoinbaseAccount::Processor.new(@wallet)
      assert_equal "unknown_original_transfer_cost", processor.process.reason
      origin = @account.holdings.find_by!(date: Date.current)
      origin.set_manual_cost_basis!(50)
      anchor = processor.preview_manual_basis_anchor(current_holding_id: origin.id)
      processor.process(current_holding_id: origin.id, manual_basis_anchor: anchor)

      travel 1.day
      date = Date.current
      security.prices.create!(date: date, price: 100, currency: "EUR", provisional: false)
      cold_fx = ExchangeRate.where(from_currency: "USD", to_currency: "EUR", date: date)
      assert_not cold_fx.exists?
      foreign_buy = activity("foreign-buy", "buy", "1", Time.current - 1.minute).merge(
        "native_amount" => money("102", "USD"), "buy" => { "subtotal" => money("100", "USD"),
          "total" => money("102", "USD"), "fee" => money("2", "USD") })
      provider = mock("Coinbase wallet provider")
      @item.stubs(:coinbase_provider).returns(provider)
      provider.expects(:get_accounts).with(budget: anything).twice.returns(fixture.listing([
        wallet_snapshot.merge("balance" => money("2", "SOL"), "native_balance" => money("200"))
      ]))
      provider.expects(:get_transactions).with(@wallet.account_id, limit: nil, budget: anything).twice.returns([ opening, foreign_buy ])
      fixture.roster.values.flat_map(&:keys).excluding(@wallet.account_id).each do |id|
        provider.expects(:get_transactions).with(id, limit: nil, budget: anything).twice.returns([])
      end
      ExchangeRate.stubs(:provider).returns(Provider::Frankfurter.new)
      quote = { date: date.iso8601, base: "USD", quote: "EUR", rate: 0.8 }
      fx_request = stub_request(:get, "https://api.frankfurter.dev/v2/rates?base=USD&quotes=EUR&from=#{date}&to=#{date}")
        .to_return({ body: [ quote.merge(base: "CHF") ].to_json }, { body: [ quote ].to_json })
      syncer = CoinbaseItem::Syncer.new(@item)
      sync = Struct.new(:window_start_date, :window_end_date).new
      @item.expects(:schedule_account_syncs).with(account_ids: [ @account.id ], parent_sync: sync,
        window_start_date: nil, window_end_date: nil).once.returns([])

      assert_no_changes -> { published_state } do
        error = assert_raises(CoinbaseAccount::BasisProjector::MissingSettlementFx) { syncer.perform_sync(sync) }
        assert_includes error.message, "USD/EUR on #{date}"
      end
      assert_requested fx_request, times: 1
      assert_not cold_fx.exists?

      syncer.perform_sync(sync)
      assert_requested fx_request, times: 2
      assert_equal 0.8.to_d, cold_fx.sole.rate
      current = @account.holdings.find_by!(date: date)
      assert_equal [ 2.to_d, 65.8.to_d ], [ current.qty, current.cost_basis ]
      entry = @account.entries.find_by!(external_id: "coinbase_txn_foreign-buy")
      assert_equal [ "USD", 102.to_d, 2.to_d ], [ entry.currency, entry.amount, entry.entryable.fee ]
    end
  end

  private
    def money(amount, currency = "EUR") = { "amount" => amount, "currency" => currency }

    def activity(id, type, quantity, at)
      { "id" => id, "type" => type, "status" => "completed", "created_at" => at.iso8601, "amount" => money(quantity, "SOL") }
    end

    def published_state
      [ @item.reload.attributes, @wallet.reload.attributes, @account.reload.attributes,
        @account.holdings.order(:id).map(&:attributes), @account.balances.order(:id).map(&:attributes),
        @account.entries.order(:id).includes(:entryable).map { |entry| [ entry.attributes, entry.entryable.attributes ] },
        ExchangeRate.order(:id).map(&:attributes) ]
    end
end

class AcceptedPriceConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @security = Security.create!(ticker: "BTCEUR", exchange_operating_mic: "BNCX")
  end

  teardown do
    if @security
      @security.prices.delete_all
      @security.delete
    end
  end

  test "ordinary refresh does not overwrite a final quote inserted after it read a missing price" do
    assert_committed_quote_survives(initially_provisional: false)
  end

  test "ordinary refresh does not overwrite a final edit committed after it read a provisional price" do
    assert_committed_quote_survives(initially_provisional: true)
  end

  private
    def assert_committed_quote_survives(initially_provisional:)
      travel_to Time.utc(2026, 11, 27, 12) do
        date = Time.current.utc.to_date
        quote = @security.prices.where(date: date, currency: "EUR")
        quote.create!(price: 100, provisional: true) if initially_provisional
        writer = Security::Price.lease_connection
        writer_pid = writer.select_value("SELECT pg_backend_pid()")
        ready = Queue.new
        resume = Queue.new
        provider = mock("BNCX price provider")
        provider.expects(:fetch_security_prices).once.returns(Provider::Response.new(success?: true,
          data: [ Provider::SecurityConcept::Price.new(symbol: @security.ticker, date: date, price: 200,
            currency: "EUR", exchange_operating_mic: "BNCX") ], error: nil))
        importer = Security::Price::Importer.new(security: @security, security_provider: provider, start_date: date, end_date: date)

        worker = Thread.new do
          Security::Price.with_connection do |connection|
            pid = connection.select_value("SELECT pg_backend_pid()")
            # Pause at the already-built SQL, after even a last-minute Ruby recheck would have run.
            barrier = Object.new
            barrier.define_singleton_method(:start) do |_, _, payload|
              if payload[:connection] == connection && payload[:sql].start_with?('INSERT INTO "security_prices"')
                ready << pid
                Timeout.timeout(10) { resume.pop }
              end
            end
            barrier.define_singleton_method(:finish) { |*, **| }
            ActiveSupport::Notifications.subscribed(barrier, "sql.active_record") { importer.import_provider_prices }
          end
        end
        begin
          assert_not_equal writer_pid, Timeout.timeout(10) { ready.pop }
          writer.transaction do
            row = initially_provisional ? quote.sole : quote.new
            row.update!(price: 345, provisional: false, updated_at: 1.hour.ago)
          end
          assert_not writer.transaction_open?, "the accepted edit must commit before releasing the importer"
          accepted = quote.sole.attributes
          resume << true
          assert worker.join(10), "refresh did not finish"
          assert_equal accepted, writer.uncached { quote.sole.attributes }
          assert_equal 0, worker.value
        ensure
          resume << true
          unless worker.join(10)
            worker.kill
            worker.join
          end
        end
      end
    end
end
