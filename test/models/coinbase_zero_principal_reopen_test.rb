require "test_helper"
require "support/coinbase_close_provider_fixture"

class CoinbaseZeroPrincipalReopenTest < ActiveSupport::TestCase
  ROSTER = {
    "btc" => { "btc" => "BTC" },
    "eth" => { "eth" => "ETH", "eth-secondary" => "ETH", "eth-staked" => "ETH2" },
    "sol" => { "sol" => "SOL", "sol-secondary" => "SOL" }
  }.freeze
  WALLETS = ROSTER.values.reduce({}, :merge).freeze
  BASIS_KEYS = %w[cost_basis cost_basis_source cost_basis_locked].freeze
  POSITION_KEYS = %w[qty price amount] + BASIS_KEYS

  [ [ "eth", "staking_reward", "8", "USD" ], [ "sol", "interest", "0.00", "EUR" ] ].each do |id, type, mark, currency|
    test "an anchored #{id.upcase} liquidation reopens with #{type} and no added principal" do
      at_day(24) do
        setup_roster
        control = id == "eth" ? "sol" : "eth"
        receive = activity(id, "original", "receive", 23, "2", mark: "35")
        unknown = activity(control, "unknown", "receive", 23, "1", mark: "99")
        btc = settlement("btc", "paid-buy", "buy", 23, "2", "100", "103", "3")
        rows = { id => [ receive ], control => [ unknown ], "btc" => [ btc ] }
        quantities = { id => "2", control => "1", "btc" => "2" }
        @closes.record("#{id.upcase}EUR", { day(23) => 30, day(24) => 42, day(26) => 70 })
        @closes.record("#{control.upcase}EUR", (23..26).to_h { |n| [ day(n), 33 ] })
        @closes.record("BTCEUR", (23..26).to_h { |n| [ day(n), 60 ] })
        publish(rows, quantities)

        origin = holding(id, 24)
        assert_equal [ nil, nil, false ], origin.attributes.values_at(*BASIS_KEYS)
        assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) { processor(id).preview_manual_basis_anchor(current_holding_id: origin.id) }
        origin.set_manual_cost_basis!(0)
        assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) { processor(id).preview_manual_basis_anchor(current_holding_id: origin.id) }
        origin.set_manual_cost_basis!(40)
        locked_row = origin.reload.attributes
        replay = processor(id).process(current_holding_id: origin.id)
        assert_equal "unknown_original_transfer_cost", replay.reason
        assert_equal locked_row, origin.reload.attributes
        opening = processor(id).preview_manual_basis_anchor(current_holding_id: origin.id)
        assert_equal "40.0", opening.dig("holding", "cost_basis")
        activated = processor(id).process(current_holding_id: origin.id, manual_basis_anchor: opening)
        assert_equal [ 40.to_d, nil ], [ activated.basis, activated.reason ]
        retained_origin = origin.reload.attributes
        retained_anchor = anchor(id)

        at_day(25) do
          rows[id] = [ settlement(id, "sell-all", "sell", 25, "-2", "100", "98", "2"), receive ]
          quantities[id] = "0"
          publish(rows, quantities)
          assert_equal [ 0, 0, 0, nil, nil, false ], position(id, 25)
          assert_nil entry(id, "sell-all").entryable.realized_gain_loss
        end

        at_day(27) do
          # The first poll of the day-26 reward is on day 27, so day 26
          # must be derived by the child rather than copied from the parent.
          rows[id] = [ activity(id, "reward", type, 26, "0.25", mark: mark, currency: currency), *rows.fetch(id) ]
          quantities[id] = "0.25"
          parent = publish(rows, quantities) do
            assert_equal [ 0.25.to_d, 80, 20, 0, "calculated", false ], position(id, 27)
            assert_equal [ 20, 0 ], @accounts.fetch(id).reload.attributes.values_at("balance", "cash_balance")
          end
          reward = entry(id, "reward")
          trade = reward.entryable
          assert_equal [ 0, 0.25.to_d, mark.to_d * 4, 0, currency, "Interest" ],
            [ reward.amount, trade.qty, trade.price, trade.fee, trade.currency, trade.investment_activity_label ]
          assert_equal rows[id].first.fetch("native_amount"), trade.extra.dig("coinbase", "raw", "native_amount")
          assert_nil trade.extra.dig("coinbase", "native_acquisition_cost")
          assert_nil trade.unrealized_gain_loss
          assert_empty @links.fetch(id).provider.reload.raw_transactions_payload.fetch("verified_settlement_fx_v1")
          assert_nil holding(id, 26).account_provider_id
          assert_equal [ 0.25.to_d, 70, 17.5.to_d, 0, "calculated", false ], position(id, 26)
          assert_equal [ 17.5.to_d, 0 ], @accounts.fetch(id).balances.find_by!(date: day(26)).attributes.values_at("balance", "cash_balance")
          assert_equal [ 0, 0, 0, nil, nil, false ], position(id, 25)
          assert_equal [ 2, 30, 60, nil, nil, false ], position(id, 23)
          assert_equal [ 1, 33, 33, nil, nil, false ], position(control, 26)
          assert_equal [ 1, 80, 80, nil, nil, false ], position(control, 27)
          assert_equal [ 2, 60, 120, 51.5.to_d, "calculated", false ], position("btc", 26)
          assert_equal [ 2, 80, 160, 51.5.to_d, "calculated", false ], position("btc", 27)
          assert_equal [ 103, 3 ], [ entry("btc", "paid-buy").amount, entry("btc", "paid-buy").entryable.fee ]
          assert_equal retained_origin, origin.reload.attributes
          assert_equal retained_anchor, anchor(id)
          assert_equal 3, @accounts.fetch(id).entries.count
          assert_no_changes -> { financial_rows(id) } do
            publish(rows, quantities)
            replay = processor(id).process(current_holding_id: holding(id, 27).id)
            assert_equal [ 0, nil, "manual_opening_basis_forward_only" ], [ replay.basis, replay.reason, replay.basis_origin ]
            SyncJob.perform_now(parent)
            parent.children.each { |child| SyncJob.perform_now(child) }
          end

          rows[id] = [ activity(id, "new-transfer", "receive", 27, "1", mark: "500"), *rows[id] ]
          quantities[id] = "1.25"
          assert_no_changes -> { [ financial_rows(id), anchor(id) ] } do
            failed = run_parent(rows, quantities)
            assert_predicate failed, :failed?
            assert_includes failed.error, "unknown_original_transfer_cost"
            assert_empty failed.children
          end

          # A matching digest cannot make a zero/missing manual seed valid.
          wallet = @links.fetch(id).provider.reload
          payload = wallet.raw_transactions_payload.deep_dup
          altered = payload.fetch(CoinbaseAccount::BasisProjector::ANCHOR_KEY)
          manual = altered.fetch("opening").fetch("holding")
          if id == "eth"
            manual["cost_basis"] = "0.0"
          else
            manual.delete("cost_basis")
          end
          altered["opening_sha256"] = CoinbaseAccount::ActivityHistory.digest(altered.fetch("opening"))
          wallet.update!(raw_transactions_payload: payload)
          assert_no_changes -> { financial_rows(id) } do
            assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) { processor(id).process(current_holding_id: holding(id, 27).id) }
            child = @accounts.fetch(id).reload.sync_later
            SyncJob.perform_now(child)
            assert_predicate child.reload, :failed?
            assert_includes child.error, "manual basis anchor"
          end
        end
      end
    end
  end

  test "closed replay derives a known reward zero from the provider close while an unknown receipt poisons the average" do
    at_day(27) do
      setup_roster
      reward = activity("eth", "reward-only", "staking_reward", 26, "0.25", mark: "0")
      unknown = activity("sol", "unknown", "receive", 26, "1", mark: "99")
      interest = activity("sol", "interest", "interest", 26, "0.25", mark: "7")
      @closes.record("ETHEUR", { day(26) => 70 })
      @closes.record("SOLEUR", { day(26) => 30 })
      publish({ "eth" => [ reward ], "sol" => [ interest, unknown ] }, { "eth" => "0.25", "sol" => "1.25" })
      assert_equal [ 0.25.to_d, 70, 17.5.to_d, 0, "calculated", false ], position("eth", 26)
      assert_equal [ 0.25.to_d, 80, 20, 0, "calculated", false ], position("eth", 27)
      assert_equal [ 1.25.to_d, 30, 37.5.to_d, nil, nil, false ], position("sol", 26)
      assert_equal [ 1.25.to_d, 80, 100, nil, nil, false ], position("sol", 27)
      current = holding("eth", 27)
      assert_equal 0, current.known_cost_basis
      assert_predicate current, :cost_basis_known?
      assert_equal Money.new(0, "EUR"), current.avg_cost
      assert_nil holding("sol", 27).known_cost_basis
      assert_nil holding("sol", 27).avg_cost
      current.update!(cost_basis_source: "provider")
      assert_nil current.reload.known_cost_basis
      current.update!(cost_basis_source: "calculated")
      accepted_trade = entry("eth", "reward-only").entryable
      accepted_trade.extra.fetch("coinbase").delete("accepted_facts_v1")
      accepted_trade.save!
      assert_nil current.reload.known_cost_basis, "a calculated tag alone cannot verify zero"
    end
  end

  private
    def day(n) = Date.new(2026, 11, n)

    def at_day(n, &block)
      Time.use_zone("UTC") do
        # Nested travel_to blocks aren't supported by Rails.
        prior = Time.current
        travel_to(day(n).in_time_zone.change(hour: 18))
        block.call
      ensure
        travel_to(prior)
      end
    end

    def setup_roster
      family = families(:dylan_family)
      family.update!(currency: "EUR")
      @item = family.coinbase_items.create!(name: "Zero principal fixture", api_key: "fixture-key", api_secret: OpenSSL::PKey::EC.generate("prime256v1").to_pem)
      @links = {}
      @accounts = ROSTER.keys.index_with do |id|
        asset = WALLETS.fetch(id)
        source = @item.coinbase_accounts.create!(account_id: id, currency: asset, name: asset, current_balance: 0)
        account = family.accounts.create!(name: asset, currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
        @links[id] = AccountProvider.create!(account: account, provider: source)
        Security.create!(ticker: "#{asset}EUR", exchange_operating_mic: "BNCX", offline: false)
        stub_request(:get, "https://api.coinbase.com/v2/prices/#{asset}-EUR/spot").to_return(json(data: money("80", "EUR").merge("base" => asset)))
        account
      end
      @closes = CoinbaseCloseProviderFixture.new
      stub_snapshot({}, {})
      @item.import_latest_coinbase_data(admitted_roster: ROSTER)
    end

    def stub_snapshot(rows, quantities)
      listing = WALLETS.map do |id, asset|
        { "id" => id, "name" => id, "balance" => money(quantities.fetch(id, "0"), asset) }
      end
      stub_page("/v2/accounts", listing)
      WALLETS.each_key { |id| stub_page("/v2/accounts/#{id}/transactions", rows.fetch(id, [])) }
    end

    def stub_page(path, rows)
      stub_request(:get, "https://api.coinbase.com#{path}?limit=100").with(headers: { "Authorization" => /\ABearer \S+\z/ })
        .to_return(json(data: rows, pagination: { next_uri: nil }))
    end

    def json(**payload) = { headers: { "Content-Type" => "application/json" }, body: payload.to_json }
    def money(amount, currency) = { "amount" => amount, "currency" => currency }

    def activity(id, occurrence, type, n, qty, mark:, currency: "EUR")
      { "id" => occurrence, "type" => type, "status" => "completed", "created_at" => "#{day(n)}T10:00:00Z",
        "amount" => money(qty, WALLETS.fetch(id)), "native_amount" => money(mark, currency) }
    end

    def settlement(id, occurrence, type, n, qty, subtotal, total, fee)
      activity(id, occurrence, type, n, qty, mark: total).merge(
        type => { "subtotal" => money(subtotal, "EUR"), "total" => money(total, "EUR"), "fee" => money(fee, "EUR") })
    end

    def run_parent(rows, quantities)
      stub_snapshot(rows, quantities)
      parent = @item.reload.sync_later
      SyncJob.perform_now(parent)
      parent.reload
    end

    def publish(rows, quantities)
      parent = run_parent(rows, quantities)
      refute parent.failed?, parent.error
      assert_equal @accounts.values.map(&:id).sort, parent.children.pluck(:syncable_id).sort
      yield if block_given?
      parent.children.each do |child|
        assert_equal "Account", child.syncable_type
        SyncJob.perform_now(child)
        assert_predicate child.reload, :completed?, child.error
      end
      assert_predicate parent.reload, :completed?, parent.error
      parent
    end

    def processor(id) = CoinbaseAccount::Processor.new(@links.fetch(id).provider.reload)
    def anchor(id) = @links.fetch(id).provider.reload.raw_transactions_payload.fetch(CoinbaseAccount::BasisProjector::ANCHOR_KEY)
    def holding(id, n) = @accounts.fetch(id).holdings.find_by!(date: day(n), currency: "EUR")
    def position(id, n) = holding(id, n).attributes.values_at(*POSITION_KEYS)
    def entry(id, occurrence) = @accounts.fetch(id).entries.find_by!(external_id: "coinbase_txn_#{occurrence}")

    def financial_rows(id)
      account = @accounts.fetch(id).reload
      [ account.attributes.except("updated_at"),
        account.holdings.order(:id).map { |row| row.attributes.except("updated_at") },
        account.balances.order(:id).map { |row| row.attributes.except("updated_at") },
        account.entries.order(:id).includes(:entryable).map { |row| [ row.attributes, row.entryable.attributes ] } ]
    end
end
