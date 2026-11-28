# frozen_string_literal: true

require "test_helper"

class CoinbaseAccount::ActivityHistoryTest < ActiveSupport::TestCase
  test "settlement FX evidence is a detached view of the retained payload key" do
    key = "verified_settlement_fx_v1"
    proof = { "rows" => [ { "rate" => +"0.8000" } ] }
    payload = { key => proof }
    history = CoinbaseAccount::ActivityHistory.new(payload, primary: "staked", asset: "SOL", currency: "EUR")

    assert_equal proof, history.settlement_fx_evidence
    history.settlement_fx_evidence.fetch("rows").first.fetch("rate").replace("0.9")
    assert_equal "0.8000", payload.dig(key, "rows", 0, "rate")
    proof.fetch("rows").first.fetch("rate").replace("0.7")
    assert_equal "0.8000", history.settlement_fx_evidence.dig("rows", 0, "rate")
    assert_nil normalize([]).settlement_fx_evidence
  end

  test "unstaking is a paired zero-cash movement between distinct wallets" do
    rows = [ event("opening", "tx", "2", "staked"),
      event("unstake-out", "unstaking_transfer", "-2", "staked", second: 2),
      event("unstake-in", "unstaking_transfer", "2", "funding", second: 3) ]
    history = normalize(rows, staked: "0", funding: "2")
    out, incoming = history.events.last(2)
    assert_equal({ "wallet_id" => "funding", "transaction_id" => "unstake-in" }, out.pair)
    assert_equal({ "wallet_id" => "staked", "transaction_id" => "unstake-out" }, incoming.pair)
    assert_equal [ "coinbase_txn_unstake-out" ], out.external_ids("staked")
    assert_equal [ "coinbase_txn_funding:unstake-in" ], incoming.external_ids("staked")
    assert_equal [ -2.to_d, 2.to_d ], [ out.qty, incoming.qty ]
    assert [ out, incoming ].all? { |e| e.label == "Transfer" && e.amount.zero? && e.fee.zero? && e.acquisition_cost.nil? }

    ambiguous = rows + [ event("other-in", "unstaking_transfer", "2", "funding", second: 4) ]
    assert normalize(ambiguous).events.none?(&:pair)
    assert_nil normalize(rows.first(2)).events.last.pair
  end

  test "Advanced Trade uses each base-leg fill and quote commission rather than the native mark" do
    buy = fill("one", "BUY", "2", "0.30")
    other_buy = fill("two", "BUY", "1", "0.12")
    sell = fill("three", "SELL", "-1", "0.40", second: 2)
    fills = normalize([ sell, buy, other_buy ]).events.index_by(&:id)
    assert_equal %w[one three two], fills.keys.sort
    buy_fill, other_fill, sale_fill = fills.values_at("one", "two", "three")
    assert_equal [ "EUR", 50.to_d, 0.30.to_d, 100.30.to_d, 100.30.to_d, "Buy" ],
      [ buy_fill.currency, buy_fill.price, buy_fill.fee, buy_fill.amount, buy_fill.acquisition_cost, buy_fill.label ]
    assert_equal 50.12.to_d, other_fill.acquisition_cost
    assert_equal [ -49.60.to_d, 0.40.to_d, nil, "Sell" ], [ sale_fill.amount, sale_fill.fee, sale_fill.acquisition_cost, sale_fill.label ]
    assert fills.values.all?(&:verified_settlement)
    assert_equal [ %w[coinbase_txn_one], %w[coinbase_txn_two] ], [ buy_fill, other_fill ].map { |e| e.external_ids("staked") }
    assert_equal buy_fill.order_id, other_fill.order_id
  end

  test "Advanced Trade refuses contradictory sides, quote legs, and missing commissions" do
    row = fill("one", "BUY", "2", "0.30")
    [ row.dig("advanced_trade_fill").merge("order_side" => "SELL"),
      row.dig("advanced_trade_fill").merge("product_id" => "ETH-SOL"),
      row.dig("advanced_trade_fill").except("commission") ].each do |details|
      assert_raises(CoinbaseAccount::ActivityHistory::Invalid) { normalize([ row.merge("advanced_trade_fill" => details) ]) }
    end
  end

  test "nonzero residuals require both bounded units and a strictly sub-cent current value" do
    row = event("reward", "staking_reward", "1.0000001", "staked")
    history = normalize([ row ], staked: "1", funding: "0")
    assert_equal "0.0000001", project(history, 99_999.to_d).precision_residual.fetch("quantity")
    assert_equal "0.0099999", project(history, 99_999.to_d).precision_residual.fetch("absolute_value_bound")
    assert_equal "quantity_mismatch", project(history, 100_000.to_d).reason
    assert_equal "quantity_mismatch", project(history, nil).reason
    assert_equal "quantity_mismatch", project(history, 0.to_d).reason
    over = normalize([ row.merge("amount" => { "amount" => "1.000000100000000001", "currency" => "SOL" }) ], staked: "1", funding: "0")
    assert_equal "quantity_mismatch", project(over, 1.to_d).reason
  end

  test "a buy with only a verified reverse transaction link uses the supplemental fee once" do
    modern = event("buy-txn", "buy", "2", "staked").merge("buy" => { "subtotal" => money("100") })
    detail = event("buy-order", "buy", "2", "staked").merge("fee" => money("2"), "transaction" => { "id" => "buy-txn" })
    matched = normalize([ modern ], buys: [ detail ]).events.sole
    assert_equal [ "coinbase_txn_buy-txn", "coinbase_buy_buy-order" ], matched.external_ids("staked")
    assert_equal [ 102.to_d, 50.to_d, 2.to_d, 102.to_d, "explicit", true ],
      [ matched.amount, matched.price, matched.fee, matched.acquisition_cost, matched.fee_status, matched.verified_settlement ]
    assert_equal detail, matched.row.fetch("linked_legacy_order")
    assert_equal modern, matched.row.except("linked_legacy_order")
  end

  test "a linked sell with an unsupported fee unit and a crypto send retain raw fees without extra debits" do
    sale = event("sale", "sell", "-2", "staked").merge("sell" => { "id" => "order", "total" => money("98") })
    detail = event("order", "sell", "2", "staked").merge("subtotal" => money("100"), "fee" => money("0.1", "SOL"))
    network = { "transaction_fee" => money("0.001", "SOL") }
    send = event("send", "send", "-0.501", "funding", second: 2).merge("network" => network)
    sale_event, send_event = normalize([ sale, send ], sells: [ detail ]).events

    assert_equal [ -2.to_d, -98.to_d, 0.to_d, "different_currency", false ],
      [ sale_event.qty, sale_event.amount, sale_event.fee, sale_event.fee_status, sale_event.verified_settlement ]
    assert_equal detail, sale_event.row.fetch("linked_legacy_order")
    assert_equal [ -0.501.to_d, 0.to_d, 0.to_d, "network_fee_in_raw_evidence" ],
      [ send_event.qty, send_event.amount, send_event.fee, send_event.fee_status ]
    assert_equal network, send_event.row.fetch("network")
  end

  test "closed-day inputs separate reward marks and economic contributions from exchange consideration" do
    exchange = event("swap", "trade", "1", "staked")
    reward = event("reward", "staking_reward", "0.000000000000000148", "staked", second: 2)
      .merge("native_amount" => money("0.04", "USD"))
    interest = event("interest", "interest", "0.249999999999999852", "staked", second: 3)
      .merge("native_amount" => money("0.00", "EUR"))
    history = normalize([ exchange, reward, interest ], staked: "1.25")
    swap, staking, accrual = history.events
    assert_equal [ 300.to_d, 300.to_d ], [ swap.price, swap.acquisition_cost ] # Existing trade consideration is not reward FMV.
    assert_nil staking.acquisition_cost
    assert_nil accrual.acquisition_cost
    assert_equal [ reward, interest ], [ staking.row, accrual.row ]
    assert_equal [ 0.04.to_d / staking.qty, 0.to_d ], [ staking.price, accrual.price ]
    assert [ staking, accrual ].all? { |event| event.amount.zero? && event.fee.zero? && event.fee_status == "net_quantity" }
    assert_equal [ 300.to_d, 0.to_d, 0.to_d ], history.events.map(&:economic_acquisition_cost)
    tracker = Holding::CostBasisTracker.new
    history.events.each { |event| tracker.buy(event.economic_acquisition_cost / event.qty, event.qty) }
    assert_equal 240.to_d, tracker.average_cost
  end

  test "a send cannot contain contradictory top-level and network fee evidence" do
    row = event("send", "send", "-0.501", "staked").merge("transaction_fee" => money("0.001", "SOL"),
      "network" => { "transaction_fee" => money("0.002", "SOL") })
    assert_match(/network fee/, assert_raises(CoinbaseAccount::ActivityHistory::Invalid) { normalize([ row ]) }.message)
  end

  private
    def event(id, type, quantity, wallet, second: 1)
      { "id" => id, "type" => type, "status" => "completed", "created_at" => "2026-01-01T12:00:0#{second}Z",
        "amount" => { "amount" => quantity, "currency" => "SOL" }, "source_currency" => "SOL", "source_wallet_id" => wallet,
        "native_amount" => { "amount" => "300.00", "currency" => "USD" } }
    end

    def fill(id, side, qty, commission, second: 1)
      event(id, "advanced_trade_fill", qty, "staked", second:).merge("advanced_trade_fill" => {
        "product_id" => "SOL-EUR", "order_id" => "same-order", "order_side" => side, "fill_price" => "50.00", "commission" => commission
      })
    end

    def money(amount, currency = "EUR")
      { "amount" => amount, "currency" => currency }
    end

    def normalize(rows, staked: "2", funding: "0", buys: [], sells: [])
      wallets = { "staked" => staked, "funding" => funding }.map { |id, balance| { "id" => id, "balance" => { "amount" => balance, "currency" => "SOL" } } }
      CoinbaseAccount::ActivityHistory.new({ "transactions" => rows, "history_complete" => true, "source_wallets" => wallets, "buys" => buys, "sells" => sells },
        primary: "staked", asset: "SOL", currency: "EUR")
    end

    def project(history, price)
      CoinbaseAccount::BasisProjector.new(history, quantity: 1.to_d, currency: "USD", current_price: price).project
    end
end
