require "test_helper"
require_relative "../support/coinbase_roster_fixture"

class CoinbaseHistoryIntegrationTest < ActiveSupport::TestCase
  [ [ "America/Los_Angeles", Time.utc(2026, 11, 27, 0, 30), "ETH" ],
    [ "Asia/Tokyo", Time.utc(2026, 11, 26, 23, 30), "SOL" ] ].each do |zone, cutoff, asset|
    test "manual #{asset} anchor uses the UTC snapshot date in #{zone}" do
      Time.use_zone(zone) do
        date = cutoff.to_date
        received_at = cutoff - 2.days
        receipt = activity("receipt", "receive", asset, "2", received_at)
        origin = nil
        travel_to cutoff do
          assert_not_equal date, Date.current
          prepare_wallet(asset, rows: [ receipt ], quantity: "2")
          origin = @wallet.holdings.find_by!(account_provider: @link, date: date)
          assert_nil origin.avg_cost
          origin.set_manual_cost_basis!(47.78)
          approved = processor.preview_manual_basis_anchor(current_holding_id: origin.id)
          assert_equal [ cutoff.iso8601(9), origin.id, date.iso8601, "47.78", true ],
            [ approved.fetch("cutoff"), *approved.fetch("holding").values_at("id", "date", "cost_basis", "cost_basis_locked") ]
          result = processor.process(current_holding_id: origin.id, manual_basis_anchor: approved)
          assert_equal "manual_opening_basis_forward_only", result.basis_origin
          assert_equal [ origin.id, date, 47.78.to_d, "calculated", false ],
            origin.reload.attributes.values_at("id", "date", "cost_basis", "cost_basis_source", "cost_basis_locked")
          assert_equal approved, @source.reload.raw_transactions_payload.dig(CoinbaseAccount::BasisProjector::ANCHOR_KEY, "opening")
        end

        travel_to cutoff + 1.day do
          sale = activity("sale", "sell", asset, "-1", Time.current - 1.minute)
          import(rows: [ receipt, sale ], quantity: "1")
          processor.process
          (received_at.to_date..date).each { |day| @security.prices.create!(date: day, price: 100, currency: "EUR") }
          provider = Provider::BinancePublic.new
          Security.any_instance.stubs(:price_data_provider).returns(provider)
          provider.expects(:fetch_security_prices).with(symbol: @security.ticker, exchange_operating_mic: "BNCX",
            start_date: received_at.to_date, end_date: date)
            .returns(quotes((received_at.to_date..date).map { |day| quote(day, 100) }))
          materializer.materialize
          assert_nil @wallet.holdings.find_by!(date: received_at.to_date).avg_cost
          assert_nil @wallet.entries.find_by!(external_id: "coinbase_txn_receipt").entryable.unrealized_gain_loss
          assert_nil @wallet.entries.find_by!(external_id: "coinbase_txn_sale").entryable.realized_gain_loss
          assert_equal [ 47.78.to_d, 47.78.to_d ], [ origin.reload.cost_basis, @wallet.holdings.find_by!(date: date.next_day).cost_basis ]
        end
      end
    end
  end

  test "manual anchor refuses a future cutoff and a local date that is not the cutoff's UTC date" do
    Time.use_zone("America/Los_Angeles") do
      cutoff = Time.utc(2026, 11, 27, 0, 30)
      travel_to cutoff do
        prepare_wallet("ETH", rows: [ activity("receipt", "receive", "ETH", "2", cutoff - 2.days) ], quantity: "2")
        origin = @wallet.holdings.find_by!(date: cutoff.to_date, account_provider: @link)
        origin.set_manual_cost_basis!(47.78)
        payload = @source.reload.raw_transactions_payload
        @source.update!(raw_transactions_payload: payload.merge("fetched_at" => (cutoff + 2.minutes).iso8601))
        error = assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) do
          processor.preview_manual_basis_anchor(current_holding_id: origin.id)
        end
        assert_match(/cutoff is in the future/, error.message)
        @source.update!(raw_transactions_payload: payload)

        origin.update!(date: Date.current)
        assert_not_equal cutoff.to_date, origin.date
        error = assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) do
          processor.preview_manual_basis_anchor(current_holding_id: origin.id)
        end
        assert_match(/dated, reconciled snapshot/, error.message)
        assert_equal [ 47.78.to_d, "manual", true ], origin.reload.attributes.values_at("cost_basis", "cost_basis_source", "cost_basis_locked")
        assert_equal payload, @source.reload.raw_transactions_payload
      end
    end
  end

  test "an old crypto LOCF is not a closed quote and cannot publish history until the provider returns that date" do
    Time.use_zone("UTC") do
      travel_to Time.utc(2026, 11, 27, 18) do
        first = Date.new(2026, 11, 12)
        gap = first.next_day
        prepare_wallet("BTC", rows: [ activity("receipt", "receive", "BTC", "2", first.to_time(:utc)) ], quantity: "2")
        closes = (first...Date.current).reject { |day| day == gap }.map { |day| quote(day, 90) }
        provider = Provider::BinancePublic.new
        provider.expects(:fetch_security_prices).with(symbol: "BTCEUR", exchange_operating_mic: "BNCX", start_date: first - 7, end_date: Date.yesterday)
          .returns(quotes(closes))
        Security::Price::Importer.new(security: @security, security_provider: provider, start_date: first, end_date: Date.yesterday).import_provider_prices
        carried = @security.prices.find_by!(date: gap, currency: "EUR")

        Security.any_instance.stubs(:price_data_provider).returns(provider)
        # Simulate an older writer that had already frozen the carried value.
        carried.update!(provisional: false)
        fetch_window = { symbol: "BTCEUR", exchange_operating_mic: "BNCX", start_date: first, end_date: Date.yesterday }
        provider.expects(:fetch_security_prices).with(**fetch_window).returns(quotes(closes), quotes(closes + [ quote(gap, 110) ])).twice
        assert_no_changes -> { [ @wallet.holdings.order(:id).map(&:attributes), @wallet.balances.order(:id).map(&:attributes) ] } do
          error = assert_raises(CoinbaseAccount::PortfolioHistoryMaterializer::Unavailable) { materializer.materialize }
          assert_equal "Coinbase closed quote unavailable for EUR on #{gap}", error.message
        end
        assert_equal [ 90.to_d, false ], carried.reload.attributes.values_at("price", "provisional")

        materializer.materialize
        assert_equal [ 110.to_d, false ], carried.reload.attributes.values_at("price", "provisional")
        assert_equal 220.to_d, @wallet.balances.find_by!(date: gap).end_non_cash_balance
        assert_equal 180.to_d, @wallet.balances.find_by!(date: first).end_non_cash_balance
      end
    end
  end

  private
    def prepare_wallet(asset, rows:, quantity:)
      family = families(:dylan_family)
      @wallet = family.accounts.create!(name: "Coinbase history integration", currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
      @item = family.coinbase_items.create!(name: "Coinbase integration", api_key: "fixture", api_secret: "fixture")
      @source = @item.coinbase_accounts.create!(name: asset, account_id: "integration-#{asset}", currency: asset)
      @link = AccountProvider.create!(account: @wallet, provider: @source)
      @security = Security.create!(ticker: "#{asset}EUR", exchange_operating_mic: "BNCX")
      @roster = CoinbaseRosterFixture.new(@item, primary: @source)
      @broker = stub("Coinbase synthetic provider", get_spot_price: money("100", "EUR"))
      CoinbaseItem.any_instance.stubs(:coinbase_provider).returns(@broker)
      import(rows:, quantity:, admitted_roster: @roster.roster)
      processor.process
    end

    def import(rows:, quantity:, admitted_roster: nil)
      listing = @roster.listing([ { "id" => @source.account_id, "balance" => money(quantity, @source.currency) } ])
      @broker.stubs(:get_accounts).returns(listing)
      @broker.stubs(:get_transactions).returns([])
      @broker.stubs(:get_transactions).with(@source.account_id, limit: nil, budget: anything).returns(rows)
      @item.import_latest_coinbase_data(admitted_roster:)
    end

    def processor = CoinbaseAccount::Processor.new(@source.reload)
    def materializer = CoinbaseAccount::PortfolioHistoryMaterializer.new(@wallet.reload, @source.reload)
    def money(amount, currency) = { "amount" => amount, "currency" => currency }

    def activity(id, type, asset, quantity, at)
      row = { "id" => id, "type" => type, "status" => "completed", "created_at" => at.iso8601,
        "amount" => money(quantity, asset), "native_amount" => money("75", "EUR") }
      if type == "sell"
        row[type] = { "subtotal" => money("75", "EUR"), "total" => money("75", "EUR"), "fee" => money("0", "EUR") }
      end
      row
    end

    def quote(date, price)
      Provider::SecurityConcept::Price.new(symbol: @security.ticker, date: date, price: price, currency: "EUR", exchange_operating_mic: "BNCX")
    end

    def quotes(data) = Provider::Response.new(success?: true, data: data, error: nil)
end
