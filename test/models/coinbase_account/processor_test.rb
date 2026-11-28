# frozen_string_literal: true

require "test_helper"
require "support/coinbase_roster_fixture"

class CoinbaseAccount::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @family.update!(currency: "USD")
    @item = CoinbaseItem.create!(
      family: @family,
      name: "Coinbase",
      api_key: "k",
      api_secret: "s"
    )
    @coinbase_account = @item.coinbase_accounts.create!(
      name: "Bitcoin Wallet",
      account_id: "cb_btc_123",
      currency: "BTC",
      current_balance: 0.5,
      raw_payload: { "native_balance" => { "amount" => "25000", "currency" => "USD" } }
    )
    @account = Account.create!(
      family: @family,
      name: "Coinbase BTC",
      balance: 0,
      currency: "USD",
      accountable: Crypto.create!(subtype: "exchange")
    )
    AccountProvider.create!(account: @account, provider: @coinbase_account)
    @security = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: "XCBS", offline: true)
    set_admitted_history([], "0.5")
    @coinbase_account.reload
  end

  # Regression for issue #2412: the bare `HoldingsProcessor` reference resolved
  # as CoinbaseAccount::Processor::HoldingsProcessor and raised an uninitialized
  # constant error that was swallowed, so holdings never refreshed.
  test "process invokes CoinbaseAccount::HoldingsProcessor" do
    CoinbaseAccount::HoldingsProcessor.any_instance.expects(:process).once

    CoinbaseAccount::Processor.new(@coinbase_account).process
  end

  test "updates linked crypto account balance from native_balance" do
    CoinbaseAccount::HoldingsProcessor.any_instance.stubs(:process).returns(nil)

    CoinbaseAccount::Processor.new(@coinbase_account).process

    @account.reload
    assert_equal 25_000.to_d, @account.balance
    assert_equal 0.to_d, @account.cash_balance
    assert_equal "USD", @account.currency
  end

  test "uses the exact Coinbase quantity for a spot-priced holding and account balance" do
    @coinbase_account.update!(current_balance: BigDecimal("0.00014884"), raw_payload: {})
    provider = mock("coinbase provider")
    provider.stubs(:get_spot_price).with("BTC-USD").returns({ "amount" => "66580" })
    CoinbaseItem.any_instance.stubs(:coinbase_provider).returns(provider)
    CoinbaseAccount::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(@security)

    assert_difference -> { @account.holdings.count }, 1 do
      CoinbaseAccount::Processor.new(@coinbase_account).process
    end

    holding = @account.holdings.find_by!(security: @security, date: Date.current)
    assert_equal BigDecimal("0.00014884"), holding.qty
    assert_equal BigDecimal("9.91"), holding.amount
    assert_equal BigDecimal("9.91"), @account.reload.balance

    assert_no_difference -> { @account.holdings.count } do
      CoinbaseAccount::Processor.new(@coinbase_account).process
    end
    assert_equal BigDecimal("0.00014884"), holding.reload.qty
  end

  test "keeps the exact Coinbase quantity when native balance is available" do
    @coinbase_account.update!(
      current_balance: BigDecimal("0.00014884"),
      raw_payload: { "native_balance" => { "amount" => "9.91", "currency" => "EUR" } }
    )
    CoinbaseAccount::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(@security)

    CoinbaseAccount::Processor.new(@coinbase_account).process

    holding = @account.holdings.find_by!(security: @security, date: Date.current)
    assert_equal BigDecimal("0.00014884"), holding.qty
    assert_equal BigDecimal("9.91"), holding.amount
    assert_equal BigDecimal("9.91"), @account.reload.balance
    assert_equal "EUR", @account.currency
  end

  test "keeps eighteen-decimal Coinbase quantities" do
    quantity = BigDecimal("0.000000000000000148")
    @coinbase_account.update!(current_balance: quantity, raw_payload: {})
    provider = mock("coinbase provider")
    provider.stubs(:get_spot_price).with("BTC-USD").returns({ "amount" => "66580" })
    CoinbaseItem.any_instance.stubs(:coinbase_provider).returns(provider)
    CoinbaseAccount::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(@security)

    CoinbaseAccount::Processor.new(@coinbase_account).process

    holding = @account.holdings.find_by!(security: @security, date: Date.current)
    assert_equal quantity, holding.qty
  end

  test "repairs a verified BTC buy in place using settlement EUR and inferred fee" do
    row = coinbase_row("b1", "buy", "0.5", "10.00")
    row["buy"] = { "id" => "order1", "subtotal" => coinbase_money("9.76"), "total" => coinbase_money("10.00") }
    old = @account.entries.create!(date: Date.current, name: "Original name", notes: "Keep my notes",
      external_id: "coinbase_txn_b1", source: "coinbase", currency: "USD", amount: -9.76.to_d,
      entryable: Trade.new(security: @security, qty: 0.5.to_d, price: 19.52.to_d, currency: "USD"))
    old_trade_id = old.entryable_id
    use_history([ row ])

    assert_no_difference -> { @account.entries.where(source: "coinbase").count } do
      run_processor
    end
    old.reload
    assert_equal old_trade_id, old.entryable_id
    assert_equal "Keep my notes", old.notes
    assert_equal "EUR", old.currency
    assert_equal 10.to_d, old.amount
    assert_equal 19.52.to_d, old.entryable.price
    assert_equal 0.24.to_d, old.entryable.fee
    assert_equal "USD", old.entryable.extra.dig("coinbase", "repair_before", "entry_currency")
    assert_equal 20.to_d, current_holding.cost_basis
    assert_no_changes -> { old.reload.entryable.extra } do
      run_processor
    end
  end

  test "explicit EUR fees appear once and disposal relieves the running basis without cash" do
    first = priced_row("b1", "buy", "2", "18", "20", "2", at: 4.days.ago).merge("native_amount" => coinbase_money("23.48", "USD"))
    sale = priced_row("s1", "sell", "-1", "30", "28", "2", at: 3.days.ago)
    last = priced_row("b2", "buy", "1", "39", "40", "1", at: 2.days.ago)
    use_history([ last, sale, first ], quantity: "2")

    assert_equal 25.to_d, run_processor.basis
    assert_equal 25.to_d, current_holding.avg_cost.amount
    source = @account.entries.where(source: "coinbase").order(:date)
    assert_equal [ 20, -28, 40 ], source.pluck(:amount)
    assert_equal [ 2, 2, 1 ], source.map { |entry| entry.entryable.fee }
    assert_nil source.find_by!(external_id: "coinbase_txn_s1").entryable.realized_gain_loss
    assert Balance::ReverseCalculator.new(@account.reload).calculate.all? { |balance| balance.cash_balance.zero? }
  end

  test "explicit alias reuses a legacy order and protected entries are unchanged" do
    first = priced_row("b1", "buy", "0.25", "10", "11", "1")
    protected_row = priced_row("b2", "buy", "0.25", "10", "11", "1")
    first["buy"]["id"] = "old_order"
    legacy = @account.entries.create!(date: Date.current, name: "Legacy",
      external_id: "coinbase_buy_old_order", source: "coinbase", currency: "EUR", amount: -11.to_d,
      entryable: Trade.new(security: @security, qty: 0.25.to_d, price: 40, currency: "EUR"))
    protected_entry = @account.entries.create!(date: Date.current, name: "Protected", user_modified: true,
      external_id: "coinbase_txn_b2", source: "coinbase", currency: "EUR", amount: -10.to_d,
      entryable: Trade.new(security: @security, qty: 0.25.to_d, price: 40, currency: "EUR"))
    use_history([ first, protected_row ])

    assert_no_difference -> { @account.entries.where(source: "coinbase").count } do
      assert_no_changes -> { [ protected_entry.reload.attributes, protected_entry.entryable.attributes ] } do
        assert_equal "additional_or_protected_native_trades", run_processor.reason
      end
    end
    assert_equal 1.to_d, legacy.reload.entryable.fee
    assert_equal "b1", legacy.entryable.extra.dig("coinbase", "transaction_id")
    assert_nil current_holding.avg_cost
  end

  test "unverified fee is not known zero and quantity mismatch blocks basis" do
    use_history([ coinbase_row("b1", "buy", "0.5", "10.00") ], quantity: "0.6")
    assert_equal "quantity_mismatch", run_processor.reason
    trade = @account.entries.find_by!(external_id: "coinbase_txn_b1").entryable
    assert_equal "unknown", trade.extra.dig("coinbase", "fee_status")
    assert_nil trade.extra.dig("coinbase", "verified_fee")
    assert_nil current_holding.avg_cost
  end

  test "internal pairs keep both identities and exact net reward units without cash" do
    @coinbase_account.update!(currency: "ETH")
    @account.update!(currency: "EUR")
    at = 2.days.ago
    reward_qty = "0.000000000000000148"
    opening = priced_row("first", "buy", "0.5", "9", "10", "1", at: 3.days.ago)
    outbound = coinbase_row("move", "staking_transfer", "-0.5", "19", at:)
    inbound = coinbase_row("move", "staking_transfer", "0.5", "19", at: at + 1.second).merge("source_wallet_id" => "secondary")
    reward = coinbase_row("reward", "staking_reward", reward_qty, "0.00", at: 1.day.ago).merge("source_wallet_id" => "secondary")
    balance = "0.500000000000000148"
    rows = [ reward, outbound, opening, inbound ].map { |row| for_asset(row) }
    use_history([], quantity: balance)
    update_anchor_history(rows, balance, native_value: "25000", wallet_balances: { @coinbase_account.account_id => "0", "secondary" => balance })

    result = run_processor
    assert_nil result.reason
    assert_equal (10.to_d / balance.to_d).round(4), result.basis
    source = @account.entries.where(source: "coinbase")
    assert_equal 4, source.count
    moves = source.where(external_id: %w[coinbase_txn_move coinbase_txn_secondary:move])
    assert_equal 2, moves.size
    assert moves.all? { |entry| entry.amount.zero? && entry.entryable.internal_movement? && entry.entryable.extra.dig("coinbase", "pair") }
    reward_trade = source.find_by!(external_id: "coinbase_txn_secondary:reward").entryable
    assert_equal reward_qty.to_d, reward_trade.qty
    assert_equal "net_quantity", reward_trade.extra.dig("coinbase", "fee_status")
    assert_equal "0.00", reward_trade.extra.dig("coinbase", "raw", "native_amount", "amount")
    assert_nil reward_trade.extra.dig("coinbase", "native_acquisition_cost")
    assert_equal balance.to_d, current_holding.qty
  end

  test "locked manual basis requires exact explicit replacement and honors later user edits" do
    use_history([ priced_row("b1", "buy", "0.5", "9", "10", "1") ])
    run_processor
    holding = current_holding
    holding.set_manual_cost_basis!(300)
    assert_no_changes -> { holding.reload.cost_basis } do
      run_processor
      assert_raises CoinbaseAccount::BasisProjector::ManualBasisConflict do
        CoinbaseAccount::Processor.new(@coinbase_account).process(manual_basis_override: { holding_id: holding.id, expected_basis: "299" })
      end
    end
    original_position = -> { [ holding.reload.attributes.except("cost_basis", "cost_basis_source", "cost_basis_locked", "updated_at"), @account.reload.attributes ] }
    assert_no_changes(original_position) do
      CoinbaseAccount::Processor.new(@coinbase_account).process(current_holding_id: holding.id,
        manual_basis_override: { holding_id: holding.id, expected_basis: "300" })
    end
    assert_equal [ 20.to_d, "calculated", false ], [ holding.reload.cost_basis, holding.cost_basis_source, holding.cost_basis_locked? ]
    assert_equal "300.0", DebugLogEntry.where(source: "CoinbaseAccount::BasisProjector").last.metadata.fetch("previous_basis")
    holding.set_manual_cost_basis!(400)
    run_processor
    assert_equal 400.to_d, holding.reload.cost_basis
  end

  test "unsupported completed activity aborts the ledger write" do
    valid = priced_row("b1", "buy", "0.5", "9", "10", "1")
    use_history([ valid, coinbase_row("x1", "unknown_future_type", "0.5", "10") ])
    assert_no_difference -> { @account.entries.where(source: "coinbase").count } do
      assert_raises(CoinbaseAccount::ActivityHistory::Invalid) { run_processor }
    end
  end

  test "clipped history cannot publish a basis even when the quantities match" do
    use_history([ priced_row("b1", "buy", "0.5", "9", "10", "1") ])
    payload = @coinbase_account.raw_transactions_payload.merge("transactions_complete" => false)
    @coinbase_account.update!(raw_transactions_payload: payload)
    assert_no_changes -> { [ @account.reload.attributes, @account.holdings.count, @account.entries.count ] } do
      assert_match(/admitted source roster/, assert_raises(CoinbaseItem::Importer::IncompleteSnapshot) { run_processor }.message)
    end
  end

  test "manual opening anchor keeps the approved value and projects verified future economics only" do
    travel_to Time.zone.parse("2026-11-27 18:00:00") do
      holding, historical = manual_anchor_fixture
      processor = CoinbaseAccount::Processor.new(@coinbase_account)
      expected = processor.preview_manual_basis_anchor(current_holding_id: holding.id)
      assert_equal "unknown_original_transfer_cost", expected.fetch("unavailable_full_replay_reason")
      assert_equal "-0.0000000114377", expected.dig("precision_residual", "quantity")
      assert_equal true, expected.dig("holding", "cost_basis_locked")
      assert_nil anchor_metadata
      assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) do
        processor.process(current_holding_id: holding.id, manual_basis_anchor: expected.merge("quantity" => "2"))
      end
      assert_nil anchor_metadata
      assert_equal [ 47.78.to_d, true ], [ holding.reload.cost_basis, holding.cost_basis_locked? ]

      holding.set_manual_cost_basis!(50)
      assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) do
        processor.process(current_holding_id: holding.id, manual_basis_anchor: expected)
      end
      assert_equal [ 50.to_d, true ], [ holding.reload.cost_basis, holding.cost_basis_locked? ]
      holding.set_manual_cost_basis!(47.78)
      expected = processor.preview_manual_basis_anchor(current_holding_id: holding.id)

      result = processor.process(current_holding_id: holding.id, manual_basis_anchor: expected)
      assert_equal 47.78.to_d, result.basis
      assert_equal "manual_opening_basis_forward_only", result.basis_origin
      assert_equal expected, anchor_metadata.fetch("opening")
      assert_equal [ 47.78.to_d, false ], [ holding.reload.cost_basis, holding.cost_basis_locked? ]

      travel 1.day
      buy = for_asset(priced_row("future_buy", "buy", "1", "49", "50", "1", at: 3.minutes.ago))
      sale = for_asset(priced_row("future_sale", "sell", "-1", "60", "58", "2", at: 2.minutes.ago))
      reward = for_asset(coinbase_row("reward", "staking_reward", "1", "48", at: 1.minute.ago))
      update_anchor_history([ reward, sale, historical, buy ], "2")
      # Fee-inclusive buy adds EUR 50, the sale relieves half of the
      # resulting EUR 97.78, and the reward adds a unit but no capital.
      assert_equal 24.445.to_d, processor.process.basis
      assert_equal 24.445.to_d, processor.process.basis
      assert_equal 24.445.to_d, current_holding.cost_basis
      assert_equal 2.to_d, @account.entries.find_by!(external_id: "coinbase_txn_future_sale").entryable.fee
      assert_equal 4, @account.entries.where(source: "coinbase").count

      current_holding.set_manual_cost_basis!(60)
      assert_equal "user_locked_basis", processor.process.reason
      assert_equal [ 60.to_d, true ], [ current_holding.cost_basis, current_holding.cost_basis_locked? ]
    end
  end

  test "anchored replay accepts a bounded forward discrepancy without changing raw reward quantities" do
    travel_to Time.zone.parse("2026-11-27 18:00:00") do
      holding, historical = manual_anchor_fixture
      processor = CoinbaseAccount::Processor.new(@coinbase_account)
      expected = processor.preview_manual_basis_anchor(current_holding_id: holding.id)
      processor.process(current_holding_id: holding.id, manual_basis_anchor: expected)
      original_anchor = anchor_metadata

      travel 1.day
      # Synthetic source units and reported wallet balance, not live Coinbase observations.
      reward = for_asset(coinbase_row("precise_reward", "staking_reward", "0.123456789123456789", "24.69", at: 1.minute.ago))
      update_anchor_history([ historical, reward ], "1.12345679", native_value: "112.345679")

      result = nil
      assert_difference -> { @account.entries.count }, 1 do
        result = processor.process
      end
      opening_principal = 47.78.to_d
      expected_basis = (opening_principal / (1.to_d + "0.123456789123456789".to_d)).round(4)
      assert_equal expected_basis, result.basis
      assert_equal "manual_opening_basis_forward_only", result.basis_origin
      assert_equal [ "1.12345679".to_d, expected_basis, "calculated", false ],
        [ current_holding.qty, current_holding.cost_basis, current_holding.cost_basis_source, current_holding.cost_basis_locked? ]
      assert_equal "-0.000000012314243211".to_d, result.residual
      assert_equal({ @coinbase_account.account_id => result.residual, "secondary" => 0.to_d }, result.wallet_residuals)
      assert_equal({
        "quantity" => "-0.000000012314243211", "wallet_quantities" => { @coinbase_account.account_id => "-0.000000012314243211", "secondary" => "0.0" },
        "unit_price" => "100.0", "currency" => "EUR", "absolute_value_bound" => "0.0000012314243211",
        "forward" => {
          "quantity" => "-0.000000000876543211", "wallet_quantities" => { @coinbase_account.account_id => "-0.000000000876543211", "secondary" => "0.0" },
          "unit_price" => "100.0", "currency" => "EUR", "absolute_value_bound" => "0.0000000876543211"
        }
      }, result.precision_residual)
      assert_equal result.precision_residual, DebugLogEntry.recent.where(source: "CoinbaseAccount::Processor")
        .find_by!(message: "Coinbase bounded quantity residual (cause unknown)", account: @account).metadata.fetch("precision_residual")

      entry = @account.entries.find_by!(external_id: "coinbase_txn_precise_reward")
      assert_equal "0.123456789123456789".to_d, entry.entryable.qty
      assert_equal reward, entry.entryable.extra.dig("coinbase", "raw")
      assert_equal 0.to_d, @account.reload.cash_balance
      assert_equal original_anchor, anchor_metadata
      assert_no_changes -> { [ @account.entries.count, entry.reload.attributes, entry.entryable.attributes, current_holding.attributes, anchor_metadata ] } do
        assert_equal result, processor.process
      end
    end
  end

  test "anchored replay refuses forward units beyond the cap even when full history reconciles" do
    travel_to Time.zone.parse("2026-11-27 18:00:00") do
      holding, historical = manual_anchor_fixture
      processor = CoinbaseAccount::Processor.new(@coinbase_account)
      expected = processor.preview_manual_basis_anchor(current_holding_id: holding.id)
      processor.process(current_holding_id: holding.id, manual_basis_anchor: expected)

      travel 1.day
      # Current residual is +0.000000088562300001, but forward is +0.000000100000000001.
      reward = for_asset(coinbase_row("over_unit_cap", "staking_reward", "0.123456890000000001", "24.69", at: 1.minute.ago))
      update_anchor_history([ historical, reward ], "1.12345679", native_value: "112.345679")

      assert_no_changes -> { [ holding.reload.attributes, anchor_metadata, @account.reload.attributes, @account.holdings.count, @account.entries.count ] } do
        assert_match(/post_anchor_quantity_mismatch/, assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) { processor.process }.message)
      end
    end
  end

  test "anchored replay values absolute forward wallet discrepancies even when they offset" do
    travel_to Time.zone.parse("2026-11-27 18:00:00") do
      @coinbase_account.update!(currency: "SOL")
      @account.update!(currency: "EUR")
      primary = @coinbase_account.account_id
      provider = mock("synthetic SOL spot quote")
      CoinbaseItem.any_instance.stubs(:coinbase_provider).returns(provider)
      provider.stubs(:get_spot_price).with("SOL-EUR").returns({ "amount" => "100" })
      use_history([], quantity: "2")
      historical = [
        for_asset(coinbase_row("receive_primary", "receive", "0.9999999", "8.74", at: 1.day.ago)),
        for_asset(coinbase_row("receive_secondary", "receive", "1.0000001", "8.74", at: 1.day.ago)).merge("source_wallet_id" => "secondary")
      ]
      update_anchor_history(historical, "2", native_value: nil, wallet_balances: { primary => "1", "secondary" => "1" })
      assert_equal "unknown_original_transfer_cost", run_processor.reason
      holding = current_holding
      holding.set_manual_cost_basis!(47.78)
      processor = CoinbaseAccount::Processor.new(@coinbase_account)
      expected = processor.preview_manual_basis_anchor(current_holding_id: holding.id)
      processor.process(current_holding_id: holding.id, manual_basis_anchor: expected)

      travel 1.day
      rewards = [
        for_asset(coinbase_row("reward_primary", "staking_reward", "0.5000001", "25", at: 1.minute.ago)),
        for_asset(coinbase_row("reward_secondary", "staking_reward", "0.4999999", "25", at: 1.minute.ago)).merge("source_wallet_id" => "secondary")
      ]
      update_anchor_history(historical + rewards, "3", native_value: nil, wallet_balances: { primary => "1.5", "secondary" => "1.5" })
      # Current balances match raw history exactly. Forward offsets require a
      # positive mark, and at EUR 50,000 their absolute sum is exactly EUR 0.01.
      %w[0 50000].each do |quote|
        provider.stubs(:get_spot_price).with("SOL-EUR").returns({ "amount" => quote })
        assert_no_changes -> { [ holding.reload.attributes, anchor_metadata, @account.reload.attributes, @account.holdings.count, @account.entries.count ] } do
          if quote == "0"
            assert_match(/valuation unavailable/, assert_raises(CoinbaseAccount::ActivityWriter::Conflict) { processor.process }.message)
          else
            assert_match(/post_anchor_quantity_mismatch/, assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) { processor.process }.message)
          end
        end
      end
      provider.stubs(:get_spot_price).with("SOL-EUR").returns({ "amount" => "100" })
      result = processor.process
      assert_equal (47.78.to_d * 2 / 3).round(4), result.basis
      assert_equal({
        "quantity" => "0.0", "wallet_quantities" => { primary => "0.0", "secondary" => "0.0" },
        "forward" => {
          "quantity" => "0.0", "wallet_quantities" => { primary => "0.0000001", "secondary" => "-0.0000001" },
          "unit_price" => "100.0", "currency" => "EUR", "absolute_value_bound" => "0.00002"
        }
      }, result.precision_residual)
    end
  end

  test "anchored replay refuses backdated and changed accepted inputs without clearing the current basis" do
    travel_to Time.zone.parse("2026-11-27 18:00:00") do
      holding, historical = manual_anchor_fixture
      processor = CoinbaseAccount::Processor.new(@coinbase_account)
      expected = processor.preview_manual_basis_anchor(current_holding_id: holding.id)
      processor.process(current_holding_id: holding.id, manual_basis_anchor: expected)
      backdated = for_asset(coinbase_row("backdated", "tx", "0", "0", at: 2.minutes.ago))
      accepted = @account.entries.find_by!(external_id: "coinbase_txn_historic_receive")
      intact_history = @coinbase_account.reload.raw_transactions_payload
      [ [ historical, backdated ], [ historical.merge("native_amount" => coinbase_money("99")) ], [] ].each do |rows|
        update_anchor_history(rows, "1", native_value: "100")
        assert_no_changes -> { [ @item.reload.attributes, @coinbase_account.reload.attributes, @account.reload.attributes,
                                 @account.holdings.order(:id).map(&:attributes), @account.balances.order(:id).map(&:attributes),
                                 @account.entries.order(:id).includes(:entryable).map { |e| [ e.attributes, e.entryable.attributes ] } ] } do
          assert_match(/anchor source evidence changed/i, assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) { processor.process }.message)
        end
      end
      @coinbase_account.update!(raw_transactions_payload: intact_history)
      assert_no_changes -> { [ holding.reload.attributes, anchor_metadata, accepted.reload.attributes, accepted.entryable.attributes ] } do
        assert_equal 47.78.to_d, processor.process.basis
      end
      future_receive = for_asset(coinbase_row("unknown_transfer", "receive", "1", "48.00", at: 1.minute.from_now))
      travel 2.minutes
      update_anchor_history([ historical, future_receive ], "2")
      assert_no_changes -> { [ holding.reload.attributes, anchor_metadata, @account.entries.count ] } do
        assert_match(/unknown_original_transfer_cost/, assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) { processor.process }.message)
      end
    end
  end

  test "source writer leaves an economically differing locked Trade and its Entry unchanged" do
    use_history([ priced_row("b1", "buy", "0.5", "9", "10", "1") ])
    run_processor
    entry = @account.entries.find_by!(external_id: "coinbase_txn_b1")
    trade = entry.entryable
    trade.update!(price: 777)
    trade.lock_attr!(:price)
    assert_empty entry.reload.locked_attributes
    assert_no_changes -> { [ entry.reload.attributes, trade.reload.attributes ] } do
      assert_equal "additional_or_protected_native_trades", run_processor.reason
    end
  end

  test "exact post-anchor liquidation with a real quote resets basis before a later repurchase" do
    travel_to Time.zone.parse("2026-11-27 18:00:00") do
      holding, historical = manual_anchor_fixture
      processor = CoinbaseAccount::Processor.new(@coinbase_account)
      expected = processor.preview_manual_basis_anchor(current_holding_id: holding.id)
      processor.process(current_holding_id: holding.id, manual_basis_anchor: expected)
      travel 10.minutes
      sale = for_asset(priced_row("sell_all", "sell", "-1", "60", "58", "2", at: 1.minute.ago))
      update_anchor_history([ historical, sale ], "0", native_value: "0")
      assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) { processor.process }
      assert_equal 47.78.to_d, holding.reload.cost_basis
      @security.prices.create!(date: Date.current, currency: "EUR", price: 60)
      assert_equal "no_open_position", processor.process.reason
      assert_nil holding.reload.cost_basis
      assert_equal 0.to_d, holding.qty

      travel 10.minutes
      purchase = for_asset(priced_row("buy_again", "buy", "2", "70", "72", "2", at: 1.minute.ago))
      update_anchor_history([ historical, sale, purchase ], "2", native_value: "70")
      assert_equal 36.to_d, processor.process.basis
      assert_equal 36.to_d, holding.reload.cost_basis
    end
  end

  test "item sync obtains the exact cold post-anchor settlement rate before publishing a foreign purchase" do
    with_cold_settlement_sync do |syncer, date|
      fx = Provider::Frankfurter.new
      ExchangeRate.stubs(:provider).returns(fx)
      row_locked = false
      request = stub_request(:get, "https://api.frankfurter.dev/v2/rates?base=USD&quotes=EUR&from=#{date}&to=#{date}").to_return do
        assert_not row_locked, "FX must be requested before any wallet/account row lock"
        assert_not @account.entries.exists?(external_id: "coinbase_txn_foreign-buy")
        { body: [ { date: date.iso8601, base: "USD", quote: "EUR", rate: 0.8 } ].to_json }
      end
      @item.expects(:schedule_account_syncs).returns([])
      observer = ->(_name, _start, _finish, _id, payload) { row_locked ||= payload.fetch(:sql).include?("FOR UPDATE") }
      ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { syncer.perform_sync(fixture_sync) }

      assert_requested request, times: 1
      assert_equal 0.8.to_d, ExchangeRate.find_by!(from_currency: "USD", to_currency: "EUR", date: date).rate
      assert_equal 64.69.to_d, current_holding.cost_basis
      assert_equal 2.to_d, current_holding.qty
      entry = @account.entries.find_by!(external_id: "coinbase_txn_foreign-buy")
      assert_equal [ "USD", 102.to_d, 2.to_d ], [ entry.currency, entry.amount, entry.entryable.fee ]
    end
  end

  test "item sync with only a future FX quote fails visibly and preserves the published snapshot and financial state" do
    with_cold_settlement_sync do |syncer, date, holding|
      ExchangeRate.stubs(:provider).returns(Provider::Frankfurter.new)
      stub_request(:get, "https://api.frankfurter.dev/v2/rates?base=USD&quotes=EUR&from=#{date}&to=#{date}")
        .to_return(body: [ { date: (date + 1).iso8601, base: "USD", quote: "EUR", rate: 0.99 } ].to_json)
      @item.expects(:schedule_account_syncs).never
      assert_no_changes -> { [ @item.reload.raw_payload, @coinbase_account.reload.attributes, holding.reload.attributes,
                               @account.reload.attributes, @account.entries.order(:id).map(&:attributes) ] } do
        error = assert_raises(CoinbaseAccount::BasisProjector::MissingSettlementFx) { syncer.perform_sync(fixture_sync) }
        assert_match(/USD\/EUR on #{date}/, error.message)
      end
      assert_nil ExchangeRate.find_by(from_currency: "USD", to_currency: "EUR", date: date)
    end
  end

  test "direct offline processor replay never fetches a cold settlement dependency" do
    with_cold_settlement_sync(provider_expectations: false) do |_syncer, date, holding, rows|
      update_anchor_history(rows, "2")
      ExchangeRate.expects(:provider).never
      assert_no_changes -> { [ @account.reload.attributes, @account.entries.count, @account.holdings.count, holding.reload.attributes, anchor_metadata ] } do
        error = assert_raises(CoinbaseAccount::BasisProjector::MissingSettlementFx) { run_processor }
        assert_includes error.message, date.iso8601
      end
    end
  end

  test "foreign identity conflict rolls back earlier source rows" do
    first = priced_row("b1", "buy", "0.25", "9", "10", "1", at: 2.days.ago)
    last = priced_row("b2", "buy", "0.25", "9", "10", "1")
    foreign = @account.entries.create!(date: Date.current, name: "Not Coinbase",
      external_id: "coinbase_txn_b2", source: "manual", currency: "EUR", amount: 10.to_d,
      entryable: Trade.new(security: @security, qty: 0.25.to_d, price: 36, currency: "EUR"))
    use_history([ first, last ])
    assert_no_changes -> { [ foreign.reload.attributes, foreign.entryable.attributes ] } do
      assert_no_difference -> { @account.entries.count } do
        assert_raises(CoinbaseAccount::ActivityWriter::Conflict) { run_processor }
      end
    end
  end

  test "sync does not schedule balance work after activity processing fails" do
    use_history([ coinbase_row("unsupported", "unknown_future_type", "0.5", "10") ])
    stub_history_provider(@coinbase_account.raw_transactions_payload.fetch("transactions"))
    @item.expects(:schedule_account_syncs).never
    syncer = CoinbaseItem::Syncer.new(@item)
    assert_raises(CoinbaseAccount::ActivityHistory::Invalid) { syncer.perform_sync(fixture_sync) }
  end

  [ [ "staking_reward", "48", "EUR" ], [ "interest", "0.00", "USD" ], [ "interest", "48", "USD" ] ].each do |type, mark, currency|
    test "item refresh adds exact #{type} units without adding its #{currency} #{mark} mark to opening principal" do
      travel_to Time.zone.parse("2026-11-27 18:00:00") do
        holding, historical = manual_anchor_fixture
        processor = CoinbaseAccount::Processor.new(@coinbase_account)
        processor.process(current_holding_id: holding.id, manual_basis_anchor: processor.preview_manual_basis_anchor(current_holding_id: holding.id))
        opening = anchor_metadata
        opening_row = holding.reload.attributes
        # A reward after the cutoff, on the very same UTC day as the opening.
        units = "0.250000000000000001"
        quantity = "1.250000000000000001"
        reward = for_asset(coinbase_row("forward-reward", type, units, mark, native_currency: currency, at: 1.minute.from_now))
        travel 1.day
        stub_history_provider([ historical, reward ], quantity: quantity)
        ExchangeRate.expects(:provider).never
        @item.stubs(:schedule_account_syncs).returns([])
        syncer = fixture_item_syncer
        syncer.perform_sync(fixture_sync)

        assert_equal [ quantity.to_d, 38.224.to_d, "calculated" ], current_holding.attributes.values_at("qty", "cost_basis", "cost_basis_source")
        assert_equal opening_row, holding.reload.attributes
        assert_equal opening, anchor_metadata
        assert_equal reward, @coinbase_account.raw_transactions_payload.fetch("transactions").last
        assert_empty @coinbase_account.raw_transactions_payload.fetch("verified_settlement_fx_v1")
        entry = @account.entries.find_by!(external_id: "coinbase_txn_forward-reward")
        trade = entry.entryable
        assert_equal [ units.to_d, (mark.to_d / units.to_d).round(10), 0.to_d, currency, "Interest" ],
          [ trade.qty, trade.price, trade.fee, trade.currency, trade.investment_activity_label ]
        assert_equal reward, trade.extra.dig("coinbase", "raw")
        assert_nil trade.extra.dig("coinbase", "native_acquisition_cost")
        assert_nil trade.realized_gain_loss
        assert_equal [ 0.to_d, 0.to_d ], [ entry.amount, @account.reload.cash_balance ]
        assert_no_changes -> { [ @account.entries.count, entry.reload.attributes, entry.entryable.attributes, current_holding.attributes, anchor_metadata ] } do
          assert_equal 38.224.to_d, processor.process.basis
          syncer.perform_sync(fixture_sync)
        end
      end
    end
  end

  test "replays an already accepted reward with its old mark witness without trusting or rewriting it as principal" do
    travel_to Time.zone.parse("2026-11-27 18:00:00") do
      holding, historical = manual_anchor_fixture
      processor = CoinbaseAccount::Processor.new(@coinbase_account)
      processor.process(current_holding_id: holding.id, manual_basis_anchor: processor.preview_manual_basis_anchor(current_holding_id: holding.id))
      travel 1.day
      row = for_asset(coinbase_row("old-reward", "staking_reward", "0.25", "48.00", at: 1.minute.ago))
      update_anchor_history([ historical, row ], "1.25")
      run_processor
      entry = @account.entries.find_by!(external_id: "coinbase_txn_old-reward")
      trade = entry.entryable
      # R5 wrote this exact raw mark into the acquisition field; the cashless
      # native columns and accepted normalized facts did not depend on it.
      legacy = trade.extra.deep_dup
      legacy.fetch("coinbase")["native_acquisition_cost"] = "48.0"
      trade.update!(extra: legacy)
      assert_no_changes -> { [ entry.reload.attributes, trade.reload.attributes, @account.entries.count ] } do
        assert_equal 38.224.to_d, run_processor.basis
      end
      assert_equal 38.224.to_d, current_holding.cost_basis

      inconsistent = legacy.deep_dup
      inconsistent.fetch("coinbase")["native_acquisition_cost"] = "480.0"
      trade.update!(extra: inconsistent)
      assert_no_changes -> { [ entry.reload.attributes, trade.reload.attributes, current_holding.attributes ] } do
        assert_raises(CoinbaseAccount::ActivityWriter::Conflict) { run_processor }
      end
    end
  end

  { "send" => "transaction_fee", "receive" => "network" }.each do |type, fee_alias|
    test "cached #{type} refuses exact network fee revisions before financial SQL and replays identical fee evidence" do
      @account.update!(currency: "EUR")
      opening = priced_row("funding", "buy", "1", "99", "100", "1", at: 2.days.ago)
      units = type == "send" ? "-0.501" : "0.501"
      quantity = (1.to_d + units.to_d).to_s("F")
      transfer = coinbase_row("movement", type, units, "25", at: 1.day.ago)
      fee = coinbase_money("0.00123456789", "BTC")
      fee_row = ->(money, location = fee_alias) do
        location == "network" ? transfer.merge("network" => { "transaction_fee" => money }) : transfer.merge("transaction_fee" => money)
      end
      original = fee_row.call(fee)
      stub_history_provider([ opening, original ], quantity: quantity)
      @item.stubs(:schedule_account_syncs).returns([])
      syncer = fixture_item_syncer
      syncer.perform_sync(fixture_sync)

      entry = @account.entries.find_by!(external_id: "coinbase_txn_movement")
      assert_equal 2, @account.entries.count
      assert_equal [ units.to_d, 0.to_d, 0.to_d ], [ entry.entryable.qty, entry.entryable.fee, entry.amount ]
      assert_equal [ quantity.to_d, 0.to_d ], [ current_holding.qty, @account.reload.cash_balance ]
      assert_equal original, entry.entryable.extra.dig("coinbase", "raw")
      assert_nil entry.entryable.extra.dig("coinbase", "verified_fee")
      entry.entryable.lock_attr!(:price)
      entry.update!(notes: "Keep protected native evidence")

      other_alias = fee_alias == "network" ? "transaction_fee" : "network"
      formatted = coinbase_money("+00.0012345678900", "BTC")
      [ fee_row.call(formatted, other_alias), original.merge(fee_row.call(formatted, other_alias)) ].each do |row|
        stub_history_provider([ opening, row ], quantity: quantity)
        assert_no_changes -> { [ @account.entries.count, entry.reload.attributes, entry.entryable.attributes ] } do
          syncer.perform_sync(fixture_sync)
        end
        assert_equal row, @coinbase_account.reload.raw_transactions_payload.fetch("transactions").last
      end

      [ fee_row.call(fee.merge("amount" => "0.001234567891")), fee_row.call(fee.merge("currency" => "ETH"), other_alias), transfer ].each do |row|
        assert_fee_refresh_refused(syncer, opening, row, quantity)
      end
    end

    test "cached #{type} refuses appearance of a previously absent network fee including explicit zero" do
      @account.update!(currency: "EUR")
      opening = priced_row("funding", "buy", "1", "99", "100", "1", at: 2.days.ago)
      units = type == "send" ? "-0.5" : "0.5"
      quantity = (1.to_d + units.to_d).to_s("F")
      transfer = coinbase_row("movement", type, units, "25", at: 1.day.ago)
      stub_history_provider([ opening, transfer ], quantity: quantity)
      @item.expects(:schedule_account_syncs).once.returns([])
      syncer = fixture_item_syncer
      syncer.perform_sync(fixture_sync)
      fee = coinbase_money("0.00", "BTC")
      row = fee_alias == "network" ? transfer.merge("network" => { "transaction_fee" => fee }) : transfer.merge("transaction_fee" => fee)
      assert_fee_refresh_refused(syncer, opening, row, quantity)
    end
  end

  test "normal item sync skips a mixed BTC account without publishing or scheduling its balances" do
    @coinbase_account.update!(raw_transactions_payload: nil)
    @item.coinbase_accounts.where.not(id: @coinbase_account.id).destroy_all
    @account.update!(plaid_account: plaid_accounts(:one))
    provider = stub("mixed BTC provider", get_accounts: [ { "id" => @coinbase_account.account_id, "balance" => coinbase_money("0.5", "BTC") } ], get_transactions: [])
    @item.stubs(:coinbase_provider).returns(provider)
    @item.expects(:schedule_account_syncs).never
    syncer = CoinbaseItem::Syncer.new(@item)
    syncer.stubs(:collect_setup_stats)
    syncer.expects(:collect_transaction_stats).never
    assert_no_changes -> { [ @account.reload.attributes, @account.holdings.count, @account.entries.count ] } do
      syncer.perform_sync(fixture_sync)
    end
    assert_raises(CoinbaseAccount::ActivityWriter::Conflict) do
      CoinbaseAccount::Processor.new(@coinbase_account).process(current_holding_id: "not-admitted")
    end
  end

  private
    def fixture_item_syncer
      CoinbaseItem::Syncer.new(@item).tap do |syncer|
        syncer.stubs(:collect_setup_stats)
        syncer.stubs(:collect_transaction_stats)
      end
    end

    def assert_fee_refresh_refused(syncer, opening, revision, quantity)
      stub_history_provider([ opening, revision ], quantity: quantity)
      written = []
      observer = ->(_name, _start, _finish, _id, payload) do
        sql = payload.fetch(:sql)
        written << sql if sql.match?(/\A(?:INSERT INTO|UPDATE|DELETE FROM) "(?:coinbase_items|coinbase_accounts|accounts|holdings|balances|trades|entries|exchange_rates)"/)
      end
      assert_no_changes -> { [ @item.reload.attributes, @item.coinbase_accounts.order(:id).map(&:attributes), @account.reload.attributes,
                               @account.holdings.order(:id).map(&:attributes), @account.balances.order(:id).map(&:attributes),
                               @account.entries.order(:id).includes(:entryable).map { |e| [ e.attributes, e.entryable.attributes ] } ] } do
        error = assert_raises(CoinbaseAccount::ActivityWriter::Conflict) do
          ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { syncer.perform_sync(fixture_sync) }
        end
        assert_match(/network fee/, error.message)
        assert_empty written, "Refusal must precede financial SQL, not just roll it back"
      end
    end

    def with_cold_settlement_sync(provider_expectations: true)
      travel_to Time.zone.parse("2026-11-27 18:00:00") do
        holding, historical = manual_anchor_fixture
        processor = CoinbaseAccount::Processor.new(@coinbase_account)
        processor.process(current_holding_id: holding.id, manual_basis_anchor: processor.preview_manual_basis_anchor(current_holding_id: holding.id))
        travel 1.day
        date = Date.current
        buy = for_asset(coinbase_row("foreign-buy", "buy", "1", "102", native_currency: "USD", at: 1.minute.ago)).merge("buy" => {
          "subtotal" => coinbase_money("100", "USD"), "total" => coinbase_money("102", "USD"), "fee" => coinbase_money("2", "USD")
        })
        ExchangeRate.where(from_currency: "USD", to_currency: "EUR", date: date).delete_all
        # A valid nearby cache row must not replace the missing settlement-day rate.
        ExchangeRate.find_or_create_by!(from_currency: "USD", to_currency: "EUR", date: date - 1) { |row| row.rate = 0.75 }
        stub_history_provider([ historical, buy ], quantity: "2") if provider_expectations
        syncer = CoinbaseItem::Syncer.new(@item)
        syncer.stubs(:collect_setup_stats)
        syncer.stubs(:collect_transaction_stats)
        yield syncer, date, holding, [ historical, buy ]
      end
    end

    def fixture_sync
      Struct.new(:window_start_date, :window_end_date).new
    end

    def manual_anchor_fixture
      @coinbase_account.update!(currency: "SOL")
      @account.update!(currency: "EUR")
      historical = for_asset(coinbase_row("historic_receive", "receive", "0.9999999885623", "8.74", at: 1.day.ago))
      use_history([], quantity: "1")
      update_anchor_history([ historical ], "1", native_value: "100")
      assert_equal "unknown_original_transfer_cost", run_processor.reason
      holding = current_holding
      holding.set_manual_cost_basis!(47.78)
      [ holding, historical ]
    end

    def for_asset(row)
      row.merge("amount" => row.fetch("amount").merge("currency" => @coinbase_account.currency),
        "source_currency" => @coinbase_account.currency)
    end

    def update_anchor_history(rows, quantity, native_value: "200", wallet_balances: { @coinbase_account.account_id => quantity })
      if native_value && quantity.to_d.positive? && @coinbase_account.currency != "BTC"
        provider = stub("valid synthetic spot", get_spot_price: coinbase_money((native_value.to_d / quantity.to_d).to_s("F")))
        CoinbaseItem.any_instance.stubs(:coinbase_provider).returns(provider)
      end
      @coinbase_account.update!(current_balance: quantity, raw_payload: native_value ? { "native_balance" => coinbase_money(native_value) } : {})
      set_admitted_history(rows, quantity, wallet_balances: wallet_balances)
    end

    def set_admitted_history(rows, quantity, wallet_balances: { @coinbase_account.account_id => quantity })
      asset = @coinbase_account.currency
      @item.coinbase_accounts.where.not(id: @coinbase_account.id).where(currency: asset).destroy_all
      fixture = CoinbaseRosterFixture.new(@item, primary: @coinbase_account, secondary_id: "secondary")
      listing = fixture.listing.map do |wallet|
        id = wallet.fetch("id")
        wallet_balances.key?(id) ? wallet.merge("balance" => coinbase_money(wallet_balances.fetch(id), wallet.dig("balance", "currency"))) : wallet
      end
      fixture.cache!(@coinbase_account, listing: listing, rows: rows)
    end

    def stub_history_provider(rows, quantity: @coinbase_account.current_balance.to_s("F"))
      provider = stub("Coinbase wallet provider")
      listing = @item.coinbase_accounts.flat_map do |wallet|
        wallet.raw_transactions_payload.fetch("source_wallets").map do |row|
          row.fetch("id") == @coinbase_account.account_id ? row.merge("balance" => coinbase_money(quantity, @coinbase_account.currency)) : row
        end
      end
      provider.stubs(:get_accounts).returns(listing)
      provider.stubs(:get_transactions).with(anything, limit: nil, budget: anything).returns([])
      provider.stubs(:get_transactions).with(@coinbase_account.account_id, limit: nil, budget: anything)
        .returns(rows.map { |row| row.except("source_wallet_id", "source_currency") })
      provider.stubs(:get_spot_price).returns(coinbase_money("100"))
      @item.stubs(:coinbase_provider).returns(provider)
    end

    def anchor_metadata
      @coinbase_account.reload.raw_transactions_payload["manual_basis_anchor_v1"]
    end

    def priced_row(id, type, quantity, subtotal, total, fee, at: Time.current)
      coinbase_row(id, type, quantity, total, at:).merge(type => {
        "subtotal" => coinbase_money(subtotal), "total" => coinbase_money(total), "fee" => coinbase_money(fee)
      })
    end

    def coinbase_money(amount, currency = "EUR")
      { "amount" => amount, "currency" => currency }
    end

    def coinbase_row(id, type, quantity, native, native_currency: "EUR", at: Time.current)
      { "id" => id, "type" => type, "status" => "completed", "created_at" => at.iso8601,
        "amount" => coinbase_money(quantity, "BTC"), "native_amount" => coinbase_money(native, native_currency),
        "source_wallet_id" => @coinbase_account.account_id, "source_currency" => "BTC" }
    end

    def use_history(rows, quantity: "0.5")
      @coinbase_account.update!(current_balance: quantity, raw_payload: { "native_balance" => coinbase_money("25000") })
      set_admitted_history(rows, quantity)
      CoinbaseAccount::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(@security)
    end

    def run_processor
      CoinbaseAccount::Processor.new(@coinbase_account).process
    end

    def current_holding
      @account.holdings.find_by!(security: @security, date: Date.current)
    end
end
