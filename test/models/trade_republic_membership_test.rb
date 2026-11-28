require "test_helper"

class TradeRepublicMembershipTest < ActiveSupport::TestCase
  include TradeRepublicSessionTestHelper

  STOCK = "US0378331005"
  PRIVATE_MARKET = "LU3176111881"

  setup do
    @item = trade_republic_items(:configured_item)
    @item.update!(session_blob: trade_republic_session_blob(expires_at: 30.minutes.from_now))
    @portfolio = trade_republic_accounts(:main_account)
    stub_request(:get, "https://api.traderepublic.com/api/v1/auth/web/session").to_return(status: 200, body: "{}")
    stub_request(:get, "https://api.traderepublic.com/api/v2/auth/account")
      .to_return(status: 200, body: { securitiesAccountNumber: @portfolio.trade_republic_account_id, currency: "EUR" }.to_json)
  end

  test "malformed membership never replaces the last good raw snapshot or observation" do
    stored = [ { "isin" => STOCK, "quantity" => "2", "price" => "10" } ]
    @portfolio.update!(raw_positions_payload: stored, holdings_snapshot_complete: true, last_positions_sync: 2.days.ago)
    observed_at = @portfolio.reload.last_positions_sync
    good = position(STOCK)
    malformed = [
      {}, { categories: nil }, { categories: {} },
      { categories: [ nil ] }, { categories: [ { categoryType: "stocksAndETFs" } ] },
      { categories: [ { categoryType: "stocksAndETFs", positions: nil } ] },
      { categories: [ { categoryType: "stocksAndETFs", positions: {} } ] },
      portfolio_payload(good, "not a position"),
      portfolio_payload(good, position("invalid")),
      portfolio_payload(good, position(PRIVATE_MARKET).merge(netSize: "NaN")),
      portfolio_payload(good, position(PRIVATE_MARKET).merge(netSize: "Infinity")),
      portfolio_payload(good, position(PRIVATE_MARKET).merge(netSize: "-1")),
      portfolio_payload(good, good)
    ]
    malformed.each do |payload|
      stub_websocket(payload)
      assert @item.import_latest_data[:success], payload.inspect
      assert_equal stored, @portfolio.reload.raw_positions_payload, payload.inspect
      assert_equal observed_at, @portfolio.last_positions_sync, payload.inspect
      assert @portfolio.holdings_snapshot_complete?, payload.inspect
      assert_equal 12_000, @portfolio.current_balance, payload.inspect
      assert_empty @subscriptions.grep(/ticker/), payload.inspect
    end
  end

  test "unpriced full membership captures the new quantity and a genuine empty snapshot closes it" do
    @portfolio.update!(raw_positions_payload: [ { "isin" => STOCK, "quantity" => "2", "price" => "10" } ])
    stub_websocket(portfolio_payload(position(PRIVATE_MARKET).merge(netSize: "3", averageBuyIn: "17"), category: "privateMarkets"))

    @item.import_latest_data
    assert @portfolio.reload.holdings_snapshot_complete?
    assert_equal [ { "isin" => PRIVATE_MARKET, "quantity" => "3", "average_cost" => "17" } ],
      @portfolio.raw_positions_payload.map { |row| row.slice("isin", "quantity", "average_cost") }
    assert_nil @portfolio.raw_positions_payload.first["price"]

    stub_websocket(categories: [])
    @item.import_latest_data
    assert @portfolio.reload.holdings_snapshot_complete?
    assert_empty @portfolio.raw_positions_payload
    assert_equal 0, @portfolio.current_balance
  end

  test "ticker currency and actual quote time survive carry-forward without relabeling" do
    travel_to Time.utc(2026, 11, 27, 12) do
      ticker_time = Time.utc(2026, 11, 25, 15, 30)
      stub_websocket(portfolio_payload(position(STOCK)), ticker: { last: { price: "200.50", currency: "USD", time: ticker_time.to_i * 1000 } })
      @item.import_latest_data
      row = @portfolio.reload.raw_positions_payload.first
      assert_equal "USD", row["price_currency"]
      assert_equal ticker_time, Time.iso8601(row.fetch("price_observed_at"))
      assert_equal "ticker", row["price_source"]
      assert_equal 12_000, @portfolio.current_balance, "USD must not be summed as EUR"
      assert_equal Time.current, @portfolio.last_positions_sync

      stub_websocket(portfolio_payload(position(STOCK).merge(netSize: "7")))
      @item.import_latest_data
      carried = @portfolio.reload.raw_positions_payload.first
      assert_equal row.slice("price", "price_currency", "price_observed_at", "price_source"),
        carried.slice("price", "price_currency", "price_observed_at", "price_source")
      assert_equal "7", carried["quantity"]
      assert_equal true, carried["price_carried_forward"]
    end
  end

  test "compact market value supplies a unit mark without inventing currency or observation time" do
    retained_balance = @portfolio.current_balance
    stub_websocket(
      portfolio_payload(position(PRIVATE_MARKET).merge(netSize: "4", marketValue: { amount: "92.00", currency: "EUR" }), category: "privateMarkets"),
      ticker: { last: { price: "999" } }
    )
    @item.import_latest_data
    row = @portfolio.reload.raw_positions_payload.first
    assert_equal BigDecimal("23"), BigDecimal(row.fetch("price"))
    assert_equal "EUR", row["price_currency"]
    assert_equal "market_value", row["price_source"]
    assert_nil row["price_observed_at"]
    assert_equal retained_balance, @portfolio.current_balance

    stub_websocket(portfolio_payload(position(STOCK)), ticker: { last: { price: "99", timestamp: "not a timestamp" } })
    @item.import_latest_data
    row = @portfolio.reload.raw_positions_payload.first
    assert_nil row["price"], "an undated, currency-unknown ticker is not a usable mark"
    assert_equal [ STOCK, "2" ], row.values_at("isin", "quantity")
    assert_nil row["price_currency"]
    assert_nil row["price_observed_at"]
    assert_equal retained_balance, @portfolio.current_balance
  end

  private
    def position(isin)
      { instrumentId: isin, netSize: "2" }
    end

    def portfolio_payload(*positions, category: "stocksAndETFs")
      { categories: [ { categoryType: category, positions: positions } ] }
    end

    def stub_websocket(portfolio = nil, ticker: nil, **payload)
      portfolio ||= payload
      @subscriptions = []
      subscriptions = @subscriptions
      socket = Object.new
      socket.define_singleton_method(:send_text) do |message|
        command, id, body = message.split(" ", 3)
        case command
        when "connect"
          @reply = "connected"
        when "sub"
          topic = JSON.parse(body).fetch("type")
          subscriptions << topic
          response = case topic
          when "cash" then { amount: "10", currency: "EUR" }
          when "compactPortfolioByType" then portfolio
          when "ticker" then ticker
          when "homeInstrumentExchange", "instrument" then {}
          when "timelineTransactions", "timelineActivityLog" then { items: [] }
          end
          @reply = response ? "#{id} A #{JSON.generate(response)}" : "#{id} E"
        end
      end
      socket.define_singleton_method(:receive) { @reply }
      socket.define_singleton_method(:close) { }
      socket.define_singleton_method(:connect) { self }
      Provider::TradeRepublicWebsocket.stubs(:new).returns(socket)
    end
end
