require "test_helper"

class CoinbasePortfolioHistoryTest < ActiveSupport::TestCase
  SOURCES = {
    "btc" => { "btc" => "BTC" },
    "eth" => { "eth" => "ETH", "eth-secondary" => "ETH", "eth-staked" => "ETH2" },
    "sol" => { "sol" => "SOL", "sol-secondary" => "SOL" }
  }.freeze
  SOURCE_CURRENCIES = SOURCES.values.reduce({}, :merge).freeze

  test "backfill preserves an interior opening valuation and original trade but values all days at market" do
    at_day(27) do
      setup_roster
      wallet = @accounts.fetch("btc")
      opening = opening_entry(wallet, 26, 777)
      original = wallet.entries.create!(date: day(24), name: "Original BTC buy", source: "coinbase",
        external_id: "coinbase_txn_initial-buy", amount: 140, currency: "EUR",
        entryable: Trade.new(security: @securities.fetch("btc"), qty: 2, price: 70, currency: "EUR", investment_activity_label: "Buy"))
      original_facts = original.attributes
      opening_facts = [ opening.attributes, opening.entryable.attributes ]
      quotes("btc", 23, [ 80, 90, 100, 110, 120 ])
      publish(rows: { "btc" => [ settlement("initial-buy", "buy", "BTC", "2", "140", 24) ] },
        quantities: { "btc" => "2" }, btc_native: "250")

      assert_equal original_facts, original.reload.attributes
      assert_equal [ original.entryable_id ], wallet.trades.ids
      assert_equal opening_facts, [ opening.reload.attributes, opening.entryable.attributes ]
      assert_equal [ 0.to_d, 250.to_d ], wallet.reload.attributes.values_at("cash_balance", "balance")
      assert_equal [ [ 2, 90, 180 ], [ 2, 100, 200 ], [ 2, 110, 220 ], [ 2, 125, 250 ] ], holding_points(wallet, 24..27)
      assert_equal [ [ 0, 0, 180 ], [ 0, 0, 200 ], [ 0, 0, 220 ], [ 0, 0, 250 ] ],
        balance_points(wallet, 24..27), "[cash, start cash, noncash] for Nov 24–27 (27 is a current observation)"
    end
  end

  test "first ownership day is present and the previous day has no phantom holdings" do
    at_day(27) do
      setup_roster
      wallet = @accounts.fetch("btc")
      opening_entry(wallet, 23, 0)
      quotes("btc", 23, [ 80, 90, 100, 110, 120 ])
      publish(rows: { "btc" => [ settlement("first-buy", "buy", "BTC", "2", "140", 24) ] }, quantities: { "btc" => "2" })

      refute wallet.holdings.where(date: ..day(23)).where.not(qty: 0).exists?
      assert_equal [ [ 0, 0, 0 ], [ 0, 0, 180 ] ], balance_points(wallet, 23..24)
      assert_equal [ [ 2, 90, 180 ] ], holding_points(wallet, 24..24)
    end
  end

  test "daily closing portfolio reader keeps the first ownership close rather than replacing it with inception" do
    at_day(27) do
      setup_roster
      wallet = @accounts.fetch("btc")
      opening_entry(wallet, 23, 0)
      quotes("btc", 23, [ 80, 90, 100, 110, 120 ])
      publish(rows: { "btc" => [ settlement("first-buy", "buy", "BTC", "2", "140", 24) ] }, quantities: { "btc" => "2" })

      assert_equal [ [ day(24), 180 ], [ day(25), 200 ], [ day(26), 220 ], [ day(27), 240 ] ],
        chart_points(wallet, 23..27).reject { |date, value| date == day(23) && value == 0 }
    end
  end

  test "paired ETH and ETH2 source legs contribute on their respective UTC dates" do
    at_day(27) do
      setup_roster
      wallet = @accounts.fetch("eth")
      quotes("eth", 23, [ 10, 20, 24, 28, 32 ])
      outbound = event("stake-out", "trade", "ETH", "-1.25", "2026-11-26T00:59:59+01:00").merge("trade" => { "id" => "stake-pair" })
      inbound = event("stake-in", "trade", "ETH2", "1.25", "2026-11-25T19:00:01-05:00").merge("trade" => { "id" => "stake-pair" })
      reward = event("reward", "staking_reward", "ETH", "0.25", "2026-11-26T12:00:00Z").merge("native_amount" => money("0", "EUR"))
      publish(rows: { "eth" => [ outbound, receive("initial-eth", "ETH", "3", 24) ], "eth-staked" => [ inbound ], "eth-secondary" => [ reward ] },
        quantities: { "eth" => "1.75", "eth-staked" => "1.25", "eth-secondary" => "0.25" })

      assert_equal [ [ day(25), -1.25.to_d, "ETH" ], [ day(26), 1.25.to_d, "ETH2" ] ],
        wallet.entries.trades.chronological.filter_map { |entry| [ entry.date, entry.entryable.qty, entry.entryable.extra.dig("coinbase", "raw", "amount", "currency") ] if entry.entryable.coinbase_paired_movement? }
      assert_equal 4, wallet.entries.trades.count
      assert_equal [ [ [ 3, 20, 60 ], [ 1.75.to_d, 24, 42 ], [ 3.25.to_d, 28, 91 ], [ 3.25.to_d, 32, 104 ] ],
        [ [ 0, 0, 60 ], [ 0, 0, 42 ], [ 0, 0, 91 ], [ 0, 0, 104 ] ] ],
        [ holding_points(wallet, 24..27), balance_points(wallet, 24..27) ]
    end
  end

  test "a bounded SOL residual is current observation evidence, not a past holding or balancing trade" do
    at_day(27) do
      setup_roster
      wallet = @accounts.fetch("sol")
      opening_entry(wallet, 23, 0)
      quotes("sol", 23, [ 30, 40, 50, 60, 70 ])
      publish(rows: { "sol-secondary" => [ settlement("sol-buy", "buy", "SOL", "2", "60", 24) ] },
        quantities: { "sol-secondary" => "2.00000001" })

      assert_equal [ 2.to_d ], wallet.trades.pluck(:qty)
      assert_equal [ "Valuation", "Trade" ], wallet.entries.chronological.pluck(:entryable_type)
      current = wallet.holdings.find_by!(date: day(27), account_provider: @links.fetch("sol"))
      assert_equal [ "2.00000001".to_d, 140.to_d ], [ current.qty, current.amount ]
      residual = DebugLogEntry.where(account: wallet, message: "Coinbase bounded quantity residual (cause unknown)").sole.metadata.fetch("precision_residual")
      assert_equal "-0.00000001".to_d, residual.fetch("quantity").to_d # projector records source minus observed
      assert_equal "-0.00000001".to_d, residual.fetch("wallet_quantities").fetch("sol-secondary").to_d
      assert_equal "0.0000007".to_d, residual.fetch("absolute_value_bound").to_d
      assert_equal [ false, [ [ 2, 40, 80 ], [ 2, 50, 100 ], [ 2, 60, 120 ] ],
        [ [ 0, 0, 0 ], [ 0, 0, 80 ], [ 0, 0, 100 ], [ 0, 0, 120 ], [ 0, 0, 140 ] ] ],
        [ wallet.holdings.where(date: ..day(23)).where.not(qty: 0).exists?, holding_points(wallet, 24..26), balance_points(wallet, 23..27) ]
    end
  end

  test "an older provider mark is retained as an observation but does not shadow dated market value after a later buy" do
    initial_buy = settlement("older-buy", "buy", "BTC", "2", "140", 24)
    at_day(25) do
      setup_roster
      quotes("btc", 24, [ 90, 100 ])
      publish(rows: { "btc" => [ initial_buy ] }, quantities: { "btc" => "2" }, btc_native: "260")
    end
    wallet = @accounts.fetch("btc")
    old_mark = wallet.holdings.find_by!(date: day(25), account_provider: @links.fetch("btc"))
    original_marks = old_mark.attributes
    prior_ledger = ledger_snapshot(wallet)
    assert_equal [ 2.to_d, 130.to_d, 260.to_d ], original_marks.values_at("qty", "price", "amount")
    at_day(27) do
      quotes("btc", 26, [ 110, 120 ])
      later_buy = settlement("later-buy", "buy", "BTC", "1", "105", 26)
      publish(rows: { "btc" => [ later_buy, initial_buy ] }, quantities: { "btc" => "3" }, btc_native: "390")

      assert_equal original_marks, old_mark.reload.attributes
      assert_equal prior_ledger, ledger_snapshot(wallet).slice(*prior_ledger.keys)
      assert_equal 2, wallet.entries.trades.count
      assert_equal [ [ 2, 90, 180 ], [ 3, 110, 330 ], [ 3, 130, 390 ] ], holding_points(wallet, [ 24, 26, 27 ])
      assert_equal [ [ 0, 0, 180 ], [ 0, 0, 200 ], [ 0, 0, 330 ], [ 0, 0, 390 ] ], balance_points(wallet, 24..27)
    end
  end

  test "a lagging quantity poll cannot subtract a later accepted buy from the earlier source history" do
    initial_buy = settlement("older-buy", "buy", "BTC", "2", "140", 24)
    at_day(25) do
      setup_roster
      quotes("btc", 24, [ 90, 100 ])
      publish(rows: { "btc" => [ initial_buy ] }, quantities: { "btc" => "2" }, btc_native: "200")
    end
    wallet = @accounts.fetch("btc")
    prior_ledger = ledger_snapshot(wallet)
    at_day(27) do
      quotes("btc", 26, [ 110, 120 ])
      later_buy = settlement("later-buy", "buy", "BTC", "1", "105", 26)
      # The listing repeats the old observation while the complete activity feed advances.
      # There is no authoritative as-of timestamp on this listing: don't assign it one.
      publish(rows: { "btc" => [ later_buy, initial_buy ] }, quantities: { "btc" => "2" }, btc_native: "200")

      assert_equal prior_ledger, ledger_snapshot(wallet).slice(*prior_ledger.keys)
      assert_equal [ 2.to_d, 1.to_d ], wallet.entries.trades.chronological.map { |entry| entry.entryable.qty }
      assert_equal 2, @links.fetch("btc").provider.reload.current_balance
      assert_equal [ [ [ 2, 90, 180 ], [ 2, 100, 200 ], [ 3, 110, 330 ] ], [ [ 0, 0, 180 ], [ 0, 0, 200 ], [ 0, 0, 330 ] ] ],
        [ holding_points(wallet, 24..26), balance_points(wallet, 24..26) ], "closed source days only; the conflicting current observation is not asserted"
    end
  end

  test "manual forward basis leaves pre-anchor holding and trade basis unknown and does not create tax gains" do
    wallet, old_ledger, origin, opening, anchor_opening = anchored_eth_history
    at_day(27) do
      assert_equal old_ledger, ledger_snapshot(wallet).slice(*old_ledger.keys)
      assert_equal opening, wallet.entries.find(opening.fetch("id")).attributes
      retained_anchor = @links.fetch("eth").provider.reload.raw_transactions_payload.fetch("manual_basis_anchor_v1").fetch("opening")
      assert_equal origin.id, retained_anchor.dig("holding", "id")
      assert_equal anchor_opening, retained_anchor
      assert_equal [ nil, nil, nil ], (23..25).map { |n| wallet.holdings.find_by!(date: day(n), security: @securities.fetch("eth")).avg_cost }
      trades = wallet.entries.trades.chronological.map(&:entryable)
      assert_nil trades.first.unrealized_gain_loss, "receipt mark is not original acquisition cost"
      assert_nil trades.second.realized_gain_loss, "verified proceeds are not verified acquisition cost"
      assert_nil trades.last.realized_gain_loss, "forward economic basis is not tax basis"
      assert_equal [ 40.to_d, 40.to_d ], [ origin.reload.avg_cost.amount, wallet.holdings.find_by!(date: day(27)).avg_cost.amount ]
      assert_equal 4, wallet.entries.count # original opening, one receipt, and two sales; no adjustment
    end
  end

  test "gain chart distinguishes a pre-anchor unknown from a known forward economic gain" do
    wallet = anchored_eth_history.first
    at_day(27) do
      gains = chart_points(wallet, 23..27, view: :gains).to_h
      assert_equal 30, gains[day(27)] # one ETH marked at 70, economic manual basis 40
      assert_equal [ nil, nil, nil ], gains.values_at(day(23), day(24), day(25)), "unknown gain is not measured EUR 0"
    end
  end

  test "ordinary replay preserves the whole ledger and economic projection, and an already completed job is a no-op" do
    args = { rows: { "btc" => [ settlement("repeat-buy", "buy", "BTC", "2", "140", 24) ] }, quantities: { "btc" => "2" } }
    before = at_day(27) do
      setup_roster
      opening_entry(@accounts.fetch("btc"), 23, 0)
      quotes("btc", 23, [ 80, 90, 100, 110, 120 ])
      publish(**args)
      economic_snapshot
    end
    parent, after = at_day(27, hour: 19) do
      parent = publish(**args)
      assert_equal before, economic_snapshot, "fresh ordinary replay may refresh cache timestamps but cannot change IDs or economics"
      [ parent, economic_snapshot(include_projection_timestamps: true) ]
    end
    at_day(27, hour: 20) do
      @broker.expects(:get_accounts).never
      SyncJob.perform_now(parent)
      parent.children.each { |child| SyncJob.perform_now(child) }
      assert_equal after, economic_snapshot(include_projection_timestamps: true), "redelivery of completed jobs must not write financial rows"
    end
  end

  private
    def day(n)
      Date.new(2026, 11, n)
    end

    def at_day(n, hour: 18, &block)
      Time.use_zone("UTC") { travel_to(day(n).in_time_zone.change(hour: hour), &block) }
    end

    def setup_roster
      @family = families(:dylan_family)
      @family.update!(currency: "EUR")
      @item = @family.coinbase_items.create!(name: "Synthetic portfolio history", api_key: "fixture-key", api_secret: "fixture-secret")
      @accounts, @securities, @links = {}, {}, {}
      SOURCES.each_key do |id|
        asset = SOURCE_CURRENCIES.fetch(id)
        @accounts[id] = @family.accounts.create!(name: "Fixture #{asset}", currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
        wallet = @item.coinbase_accounts.create!(name: asset, account_id: id, currency: asset)
        @links[id] = AccountProvider.create!(account: @accounts.fetch(id), provider: wallet)
        @securities[id] = Security.create!(ticker: "#{asset}EUR", exchange_operating_mic: "BNCX", offline: true)
      end
      @broker = stub("synthetic Coinbase client")
      CoinbaseItem.any_instance.stubs(:coinbase_provider).returns(@broker)
      # A real explicit admission of the roster, before an ordinary sync has any financial data.
      expect_snapshot(rows: {}, quantities: {})
      @item.import_latest_coinbase_data(admitted_roster: SOURCES)
    end

    def publish(rows:, quantities:, btc_native: nil)
      expect_snapshot(rows: rows, quantities: quantities, btc_native: btc_native)
      parent = @item.reload.sync_later
      SyncJob.perform_now(parent)
      refute parent.reload.failed?, parent.error
      assert_equal @accounts.values.map(&:id).sort, parent.children.pluck(:syncable_id).sort
      parent.children.each do |child|
        assert_equal "Account", child.syncable_type
        SyncJob.perform_now(child)
        assert_predicate child.reload, :completed?, child.error
      end
      assert_predicate parent.reload, :completed?, parent.error
      parent
    end

    def expect_snapshot(rows:, quantities:, btc_native: nil)
      accounts = SOURCE_CURRENCIES.map do |id, asset|
        { "id" => id, "balance" => money(quantities.fetch(id, "0"), asset) }.tap do |account|
          account["native_balance"] = money(btc_native, "EUR") if id == "btc" && btc_native
        end
      end
      @broker.expects(:get_accounts).with(budget: anything).returns(accounts).once
      SOURCE_CURRENCIES.each_key do |id|
        @broker.expects(:get_transactions).with(id, limit: nil, budget: anything).returns(rows.fetch(id, [])).once
      end
    end

    def quotes(wallet, first, prices)
      prices.each_with_index do |price, i|
        @securities.fetch(wallet).prices.create!(date: day(first + i), price: price, currency: "EUR", provisional: false)
      end
    end

    def opening_entry(wallet, n, amount)
      wallet.entries.create!(date: day(n), name: "Original manual opening", amount: amount, currency: "EUR", notes: "Retained manual observation",
        entryable: Valuation.new(kind: "opening_anchor"))
    end

    def money(amount, currency)
      { "amount" => amount, "currency" => currency }
    end

    def event(id, type, asset, qty, stamp)
      { "id" => id, "type" => type, "status" => "completed", "created_at" => stamp, "amount" => money(qty, asset) }
    end

    def settlement(id, type, asset, qty, total, n)
      event(id, type, asset, qty, "#{day(n)}T12:00:00Z").merge("native_amount" => money(total, "EUR"),
        type => { "subtotal" => money(total, "EUR"), "total" => money(total, "EUR"), "fee" => money("0", "EUR") })
    end

    def receive(id, asset, qty, n)
      event(id, "receive", asset, qty, "#{day(n)}T10:00:00Z").merge("native_amount" => money("35", "EUR"))
    end

    def holding_points(wallet, days)
      days.map do |n|
        wallet.holdings.find_by(date: day(n), currency: "EUR")&.attributes&.values_at("qty", "price", "amount")
      end
    end

    def balance_points(wallet, days)
      days.map do |n|
        wallet.balances.find_by(date: day(n), currency: "EUR")&.attributes&.values_at("end_cash_balance", "start_cash_balance", "end_non_cash_balance")
      end
    end

    def chart_points(wallet, days, view: :balance)
      period = Period.custom(start_date: day(days.first), end_date: day(days.last))
      wallet.reload.balance_series(period: period, interval: "1 day", view: view).values.map { |point| [ point.date, point.value&.amount ] }
    end

    def ledger_snapshot(wallet)
      wallet.entries.includes(:entryable).index_by(&:id).transform_values { |entry| [ entry.attributes, entry.entryable.attributes ] }
    end

    def economic_snapshot(include_projection_timestamps: false)
      @accounts.transform_values do |wallet|
        wallet.reload
        rows = [ wallet, *wallet.holdings.order(:id), *wallet.balances.order(:id) ].map do |row|
          include_projection_timestamps ? row.attributes : row.attributes.except("updated_at")
        end
        [ ledger_snapshot(wallet), rows ]
      end
    end

    def anchored_eth_history
      wallet = origin = opening = anchor_opening = old_ledger = nil
      receipt = receive("unknown-receipt", "ETH", "3", 23)
      pre_anchor_sale = settlement("old-sale", "sell", "ETH", "-1", "45", 24)
      at_day(26) do
        setup_roster
        wallet = @accounts.fetch("eth")
        opening = opening_entry(wallet, 22, 0).attributes
        quotes("eth", 23, [ 20, 30, 40, 60 ])
        publish(rows: { "eth" => [ pre_anchor_sale, receipt ] }, quantities: { "eth" => "2" })
        old_ledger = ledger_snapshot(wallet)
        origin = wallet.holdings.find_by!(date: day(26), account_provider: @links.fetch("eth"))
        assert_nil origin.avg_cost
        origin.set_manual_cost_basis!(40)
        processor = CoinbaseAccount::Processor.new(@links.fetch("eth").provider.reload)
        anchor_opening = processor.preview_manual_basis_anchor(current_holding_id: origin.id)
        assert_equal [ "unknown_original_transfer_cost", Time.current.utc.iso8601(9), "40.0" ],
          anchor_opening.values_at("unavailable_full_replay_reason", "cutoff") + [ anchor_opening.dig("holding", "cost_basis") ]
        processor.process(current_holding_id: origin.id, manual_basis_anchor: anchor_opening)
      end
      at_day(27) do
        quotes("eth", 27, [ 70 ])
        later_sale = settlement("new-sale", "sell", "ETH", "-1", "65", 27)
        publish(rows: { "eth" => [ later_sale, pre_anchor_sale, receipt ] }, quantities: { "eth" => "1" })
      end
      [ wallet, old_ledger, origin, opening, anchor_opening ]
    end
end
