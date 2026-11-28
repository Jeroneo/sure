require "test_helper"

class TradeRepublicCurrentPublicationTest < ActiveSupport::TestCase
  setup do
    travel_to Time.utc(2026, 11, 27, 19)
    @item = trade_republic_items(:configured_item)
    @portfolio = trade_republic_accounts(:main_account)
    @account = native_wallet("Publisher Portfolio", Investment.new)
    @portfolio.ensure_account_provider!(@account)
    @a = security("TR-PUBLISH-A")
    @b = security("TR-PUBLISH-B")
    @coin = security("XF000BTC0017")
    @observed = Time.utc(2026, 11, 27, 5)
    @prior = @observed - 1.day
  end

  teardown { travel_back }

  test "legacy partial cache reprices only the published set and preserves all ledger and history" do
    historical_holding(@b, date: Date.current - 3, price: 19)
    historical_holding(@a, date: Date.yesterday, price: 40, cost_basis: 15, cost_basis_locked: true, cost_basis_source: "manual")
    @account.balances.create!(date: Date.yesterday, currency: "EUR", balance: 81, start_non_cash_balance: 81)
    @account.entries.create!(date: Date.yesterday, currency: "EUR", amount: 999, name: "Retained anchor", entryable: Valuation.new(kind: "reconciliation"))
    market_price = @a.prices.create!(date: Date.current - 2, price: 50, currency: "EUR")
    @a.prices.create!(date: Date.tomorrow, price: 200, currency: "EUR")
    cache([ position(@b, qty: 8, price: 90) ], complete: false)
    previous = history(@account)

    TradeRepublicAccount::ActivitiesProcessor.any_instance.expects(:process).never
    TradeRepublicAccount::SecurityPrefetcher.any_instance.expects(:prefetch).never
    Provider::TradeRepublicClient.any_instance.expects(:sync).never
    publish

    assert_equal [ @a.id ], @account.current_holdings.pluck(:security_id)
    assert_equal 100, @account.reload.balance
    assert_equal "market", state.dig("published_positions", @a.id, "price_source")
    assert_equal (Date.current - 2).iso8601, state.dig("published_positions", @a.id, "price_date")
    assert_equal 0, @account.cash_balance
    holding = @account.current_holdings.sole
    assert_equal @portfolio.account_provider.id, holding.account_provider_id
    assert holding.cost_basis_locked?
    assert_equal 15, holding.cost_basis
    assert_equal "stale", state["valuation_status"]
    assert_equal true, state["published_partial"]
    assert_nil state["complete_observed_at"]
    assert_equal previous, history(@account)

    market_price.destroy!
    publish
    assert_equal 80, @account.reload.balance
    assert_equal "legacy", state.dig("published_positions", @a.id, "price_source")
    assert_equal Date.yesterday.iso8601, state.dig("published_positions", @a.id, "price_date")
    assert_equal previous, history(@account)
  end

  test "stored market prices outrank fresh broker marks, but unusable prices do not" do
    cache([ position(@a, price: 40), position(@b, price: 80) ])
    capture
    @a.prices.create!(date: Date.yesterday, price: 50, currency: "EUR")
    @a.prices.create!(date: Date.current, price: 90, currency: "CHF")
    @b.prices.create!(date: Date.current, price: 0, currency: "EUR")
    @b.prices.create!(date: Date.current, price: 95, currency: "CHF")
    @b.prices.create!(date: Date.tomorrow, price: 110, currency: "EUR")
    ExchangeRate.where(from_currency: "CHF", to_currency: "EUR", date: (Date.current - 6)..Date.current).delete_all
    ExchangeRate.expects(:find_or_fetch_rate).never

    publish

    assert_equal 260, @account.reload.balance
    assert_equal({ "price" => "50.0", "price_source" => "market", "price_date" => Date.yesterday.iso8601, "stale" => true },
      state.dig("published_positions", @a.id).slice("price", "price_source", "price_date", "stale"))
    assert_equal({ "price" => "80.0", "price_source" => "ticker", "price_date" => Date.current.iso8601 },
      state.dig("published_positions", @b.id).slice("price", "price_source", "price_date"))
    assert_equal "40.0", state.dig("positions", @a.id, "price")

    ExchangeRate.create!(from_currency: "CHF", to_currency: "EUR", date: Date.yesterday, rate: "0.8")
    publish
    assert_equal 296, @account.reload.balance
    assert_equal({ "price" => "72.0", "price_source" => "market", "source_currency" => "CHF", "price_date" => Date.current.iso8601 },
      state.dig("published_positions", @a.id).slice("price", "price_source", "source_currency", "price_date"))
  end

  test "an unmarkable positive quantity preserves the entire last publication" do
    cache([ position(@a, price: 50) ], at: @prior)
    capture
    publish
    cache([ position(@a, price: 60), position(@b, qty: 3, average_cost: 120) ])
    capture
    @b.prices.create!(date: Date.tomorrow, price: 200, currency: "EUR")
    before = publication(@account, @portfolio)

    assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { publish }
    assert_equal before, publication(@account, @portfolio)
    assert_equal "3.0", state.dig("positions", @b.id, "qty")
    assert_nil state.dig("positions", @b.id, "price")
  end

  test "unpriced membership closes A and publishes B from a real stored market quote" do
    historical_holding(@a, date: Date.yesterday, price: 50)
    cache([ position(@a, price: 50) ], at: @prior)
    capture
    cache([ position(@b, qty: 3, average_cost: 120) ])
    capture

    assert_equal "0.0", state.dig("positions", @a.id, "qty")
    assert_equal "3.0", state.dig("positions", @b.id, "qty")
    assert_nil state.dig("positions", @b.id, "price")
    assert_equal @observed.iso8601, state["complete_observed_at"]
    assert_equal [ @a.id ], @account.holdings.pluck(:security_id)

    @b.prices.create!(date: Date.current, price: 25, currency: "EUR")
    retained = historical_holding(@b, date: Date.current, price: 20, external_id: "retained-b",
      provider_security_id: @b.id, security_locked: true, cost_basis: 15, cost_basis_locked: true, cost_basis_source: "manual")
    identity = retained.slice(:id, :external_id, :account_provider_id, :provider_security_id, :security_locked, :cost_basis, :cost_basis_locked, :cost_basis_source)
    old = history(@account)
    publish
    assert_equal 75, @account.reload.balance
    assert_equal [ @b.id ], @account.current_holdings.pluck(:security_id)
    assert_equal identity, @account.current_holdings.sole.slice(*identity.keys)
    assert_equal 75, @account.balances.find_by!(date: Date.current).end_balance
    assert_equal old, history(@account)
  end

  test "first post-snapshot crypto buy is published once even with both ledger copies" do
    cache([], at: @prior)
    capture
    crypto, wallet = link_crypto
    trade(@account, @coin, "one-buy", 2)
    trade(wallet, @coin, "one-buy", 2)
    @coin.prices.create!(date: Date.current, price: 70, currency: "EUR")
    ledger = [ history(@account), history(wallet) ]

    publish(wallet)
    publish(@account)
    assert_equal 0, @account.reload.balance
    assert_equal 140, wallet.reload.balance
    assert_equal 2, wallet.current_holdings.sole.qty
    assert_equal [ history(@account), history(wallet) ], ledger
    assert_equal Date.current.iso8601, crypto.reload.position_snapshot["published_date"]
  end

  test "partial membership routes omitted known crypto and closes only its current portfolio copy" do
    cache([ position(@a, price: 40, at: @prior), position(@coin, qty: 1, price: 70, at: @prior) ], at: @prior)
    capture
    historical_holding(@coin, date: Date.yesterday, price: 70, qty: 1)
    publish
    crypto, wallet = link_crypto
    trade(@account, @coin, "portfolio-buy", 1)
    cache([ position(@a, qty: 3, price: 45) ], complete: false)
    capture
    before = history(@account)

    publish(wallet)
    assert_equal [ @a.id ], @account.current_holdings.pluck(:security_id)
    assert_equal 135, @account.reload.balance
    assert_equal 2, wallet.current_holdings.sole.qty
    assert_equal 140, wallet.reload.balance
    assert_equal before, history(@account)
    assert_equal true, crypto.reload.position_snapshot["published_partial"]
    assert_equal 275, Holding::CurrentForInvestmentAccounts.new([ @account.id, wallet.id ]).relation.sum(:amount)
  end

  test "current publication refuses a split with a mixed sibling without changing either wallet" do
    cache([ position(@a, price: 40), position(@coin, price: 70) ])
    capture
    crypto, wallet = link_crypto
    publish
    trade(wallet, @coin, "retained-crypto-buy", 1)
    @a.prices.create!(date: Date.current, price: 150, currency: "EUR")
    @coin.prices.create!(date: Date.current, price: 170, currency: "EUR")

    [ [ @account, wallet ], [ wallet, @account ] ].each do |requester, mixed|
      mixed.update!(plaid_account_id: plaid_accounts(:one).id)
      before = [ publication(@account, @portfolio), publication(wallet, crypto), history(@account), history(wallet) ]

      error = assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { publish(requester) }
      assert_match(/requires dedicated linked accounts/, error.message)
      assert_equal before, [ publication(@account, @portfolio), publication(wallet, crypto), history(@account), history(wallet) ]
      mixed.update!(plaid_account_id: nil)
    end
  end

  test "same day replay normalizes offsets and requires a strict actual event time" do
    Time.use_zone("UTC") do
      cache([ position(@a, qty: 2, price: 40) ])
      capture
      @portfolio.update!(raw_timeline_payload: [
        { "id" => "before", "timestamp" => "2026-11-27T04:00:00Z" },
        { "id" => "equal", "timestamp" => "2026-11-27T05:00:00Z" },
        { "id" => "after", "timestamp" => "2026-11-26T23:30:00-06:00" },
        { "id" => "future", "timestamp" => "2026-11-27T23:00:00Z" }
      ])
      %w[before equal unknown future].each { |id| trade(@account, @a, id, 10) }
      trade(@account, @a, "after", -1)
      before = history(@account)

      prior_publication = publication(@account, @portfolio)
      error = assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { publish }
      assert_match(/execution time for unknown/, error.message)
      assert_equal prior_publication, publication(@account, @portfolio)
      assert_equal before, history(@account)

      # A verified raw time resolves the ambiguity without modifying the ledger.
      @portfolio.update!(raw_timeline_payload: @portfolio.raw_timeline_payload + [
        { "id" => "unknown", "timestamp" => "2026-11-27T05:00:00Z" }
      ])
      publish
      publish
      assert_equal 1, @account.current_holdings.sole.qty
      assert_equal 40, @account.reload.balance
      assert_equal before, history(@account)
    end
  end

  test "a real foreign broker quote needs strict FX unless the quantity is zero" do
    cache([ position(@a, qty: "2.000001", price: 55, currency: "CHF"), position(@b, qty: "1.000001", price: 55, currency: "CHF") ])
    capture
    @a.prices.create!(date: Date.current, price: 99, currency: "EUR")
    ExchangeRate.where(from_currency: "CHF", to_currency: "EUR", date: (Date.current - 5)..Date.current).delete_all
    before = publication(@account, @portfolio)
    ExchangeRate.expects(:find_or_fetch_rate).never

    assert_raises(Money::ConversionError) { publish }
    assert_equal before, publication(@account, @portfolio)
    rate = ExchangeRate.create!(from_currency: "CHF", to_currency: "EUR", date: Date.current, rate: "0.8")
    publish
    assert_equal BigDecimal("242.0001"), @account.reload.balance
    assert_equal BigDecimal("242.0001"), @account.balances.find_by!(date: Date.current).end_balance
    assert_equal BigDecimal("242.0001"), @account.current_holdings.sum(:amount)
    a = @account.current_holdings.find_by!(security: @a)
    assert_equal 99, a.price
    assert_equal 44, @account.current_holdings.find_by!(security: @b).price
    assert_equal({ "holding_id" => a.id, "qty" => "2.000001", "price" => "99.0", "amount" => "198.0001", "currency" => "EUR" },
      state.fetch("published_positions").fetch(@a.id).slice("holding_id", "qty", "price", "amount", "currency"))
    assert_equal "CHF", state.dig("positions", @a.id, "currency")

    rate.destroy!
    cache([], at: @observed + 1.hour)
    capture
    publish
    assert_equal 0, @account.reload.balance
    assert_empty @account.current_holdings
  end

  private
    def native_wallet(name, accountable)
      @item.family.accounts.create!(name: name, balance: 200, cash_balance: 0, currency: "EUR", accountable: accountable)
    end

    def security(ticker)
      Security.find_or_create_by!(ticker: ticker) { |s| s.offline = true; s.name = ticker }
    end

    def cache(rows, at: @observed, complete: true)
      @portfolio.update!(raw_positions_payload: rows, last_positions_sync: at, holdings_snapshot_complete: complete)
    end

    def position(security, qty: 2, price: nil, at: @observed, currency: "EUR", average_cost: nil)
      {
        "isin" => security.ticker, "quantity" => qty.to_s, "price" => price&.to_s, "name" => security.name,
        "price_currency" => currency, "price_observed_at" => at.iso8601, "price_source" => "ticker",
        "average_cost" => average_cost&.to_s
      }
    end

    def capture
      TradeRepublicAccount::HoldingsProcessor.new(@portfolio.reload).process
    end

    def publish(wallet = @account)
      TradeRepublicAccount::BalanceMaterializer.new(wallet.reload).materialize_balances
    end

    def state
      @portfolio.reload.position_snapshot
    end

    def link_crypto
      crypto = @item.trade_republic_accounts.create!(name: "Publisher Crypto", kind: "crypto", trade_republic_account_id: "publisher-crypto", currency: "EUR")
      wallet = native_wallet("Publisher Crypto", Crypto.new(subtype: "exchange"))
      crypto.ensure_account_provider!(wallet)
      [ crypto, wallet ]
    end

    def historical_holding(security, date:, price:, qty: 2, **attributes)
      @account.holdings.create!(security: security, date: date, price: price, qty: qty, amount: qty * price, currency: "EUR",
        account_provider: @portfolio.account_provider, **attributes)
    end

    def trade(wallet, security, id, qty)
      wallet.entries.create!(date: Date.current, source: "trade_republic", external_id: "trade_republic_event_#{id}",
        currency: "EUR", name: id, amount: qty * 40, entryable: Trade.new(security: security, currency: "EUR", qty: qty, price: 40,
          extra: { "trade_republic" => { "isin" => security.ticker, "event_id" => id } }))
    end

    def history(wallet)
      [ wallet.entries, wallet.trades, wallet.holdings.where(date: ...Date.current), wallet.balances.where(date: ...Date.current) ]
        .map { |scope| scope.order(:id).map(&:attributes) }
    end

    def publication(wallet, provider)
      [ wallet.reload.attributes, wallet.holdings.order(:id).map(&:attributes), wallet.balances.order(:id).map(&:attributes),
        provider.reload.position_snapshot ]
    end
end
