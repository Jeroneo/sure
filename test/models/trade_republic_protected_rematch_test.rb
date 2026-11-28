require "test_helper"

class TradeRepublicProtectedRematchTest < ActiveSupport::TestCase
  setup do
    travel_to Time.utc(2026, 11, 28, 18)
    @portfolio = trade_republic_accounts(:main_account)
    @cash = trade_republic_accounts(:cash_account)
    family = @portfolio.trade_republic_item.family
    @wallet = family.accounts.create!(name: "Mixed portfolio", currency: "EUR", balance: 10, accountable: Investment.new)
    @sibling = family.accounts.create!(name: "Cash sibling", currency: "EUR", balance: 500, accountable: Depository.new)
    @portfolio.ensure_account_provider!(@wallet)
    @cash.ensure_account_provider!(@sibling)
    secondary = CoinbaseItem.create!(family: family, name: "Secondary provider", api_key: "test-key", api_secret: "test-secret")
    @wallet.account_providers.create!(provider: secondary.coinbase_accounts.create!(name: "Secondary account", currency: "EUR"))
    assert_not @portfolio.reload.positions_valued?

    @isin = Security.create!(ticker: "DE000TREMAT1", name: "Rematch ISIN", offline: true)
    @listed = Security.create!(ticker: "TRMATCH", name: "Rematch listing", exchange_operating_mic: "XETR")
    @entry = legacy_trade(@wallet, @isin, "retained")
    @holding = historical_holding(@wallet, @portfolio, @isin)
    legacy_trade(@sibling, @isin, "sibling").update!(user_modified: true)
    historical_holding(@sibling, @cash, @isin)
  end

  teardown { travel_back }

  test "a legacy holding listing rematches only the wallet's unprotected trade and holding" do
    prepare_publication(positions: [ position(@isin, @listed) ])
    sibling_before = financial_state(@sibling)
    entry_before = @entry.reload.attributes
    trade_before = @entry.entryable.attributes
    holding_before = @holding.reload.attributes
    isin_before = @isin.reload.attributes
    travel 1.minute

    assert_equal [ @portfolio.id ], publish

    assert_equal entry_before, @wallet.entries.where(entryable_type: "Trade").sole.attributes
    assert_equal trade_before.merge("security_id" => @listed.id, "updated_at" => Time.current), @wallet.trades.sole.attributes
    assert_equal holding_before.merge("security_id" => @listed.id, "updated_at" => Time.current), @holding.reload.attributes
    current = @wallet.holdings.find_by!(date: Date.current)
    assert_equal [ @listed.id, 2, 80 ], [ current.security_id, current.qty, current.amount ]
    assert_equal [ 80, 80 ], [ @wallet.reload.balance, @wallet.current_anchor_balance ]
    assert_equal sibling_before, financial_state(@sibling)
    assert_equal isin_before, @isin.reload.attributes
  end

  {
    edited: ->(entry) { entry.mark_user_modified! },
    excluded: ->(entry) { entry.update!(excluded: true) },
    import_locked: ->(entry) { entry.update!(import_locked: true) },
    reconciled: ->(entry) { entry.mark_reconciled! },
    entry_field_lock: ->(entry) { entry.lock_attr!(:name) },
    trade_field_lock: ->(entry) { entry.entryable.lock_attr!(:extra) }
  }.each do |protection, protect|
    test "legacy holdings refuse an ISIN rematch with #{protection} even without activity replay" do
      protect.call(@entry)
      legacy_trade(@wallet, @isin, "unprotected")
      prepare_publication(positions: [ position(@isin, @listed) ])

      assert_rematch_refused
    end
  end

  test "a legacy activity can rematch unprotected history without replaying that history" do
    other = Security.create!(ticker: "DE000TREMAT2", name: "Separate position", offline: true)
    prepare_publication(positions: [ position(other) ], events: [ execution("new", @isin, @listed) ])
    entry_before = @entry.reload.attributes
    trade_before = @entry.entryable.attributes
    sibling_before = financial_state(@sibling)
    travel 1.minute

    assert_equal [ @portfolio.id ], publish

    assert_equal entry_before, @entry.reload.attributes
    assert_equal trade_before.merge("security_id" => @listed.id, "updated_at" => Time.current), @entry.entryable.attributes
    assert_equal @listed.id, @holding.reload.security_id
    imported = @wallet.entries.find_by!(external_id: "trade_republic_event_new")
    assert_equal [ @listed.id, 2, 81 ], [ imported.entryable.security_id, imported.entryable.qty, imported.amount ]
    assert_equal sibling_before, financial_state(@sibling)
  end

  test "activity rematch refusal rolls back earlier holdings, executions and balance publication" do
    @entry.entryable.lock_attr!(:extra)
    first_isin = Security.create!(ticker: "DE000TREMAT2", name: "Earlier ISIN", offline: true)
    first_listing = Security.create!(ticker: "TRFIRST", name: "Earlier listing", exchange_operating_mic: "XETR")
    historical_holding(@wallet, @portfolio, first_isin)
    legacy_trade(@wallet, first_isin, "earlier-history")
    prepare_publication(positions: [ position(first_isin, first_listing) ], events: [
      execution("earlier", first_isin, first_listing), execution("retained", @isin, @listed)
    ])

    writes = []
    observer = ->(*args) do
      payload = args.last
      writes << payload[:sql] unless payload[:exception]
    end
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { assert_rematch_refused }
    assert writes.any? { |sql| sql.start_with?('UPDATE "holdings"') }, "the first ISIN holding was rematched before rollback"
    assert writes.any? { |sql| sql.start_with?('INSERT INTO "trades"') }, "the earlier execution was written before rollback"
  end

  private
    def legacy_trade(wallet, security, event_id)
      event = execution(event_id, security)
      wallet.entries.create!(source: "trade_republic", external_id: "trade_republic_event_#{event_id}",
        date: Date.current - 1, currency: "EUR", amount: 81, name: "Retained execution", notes: "Keep local notes",
        entryable: Trade.new(security: security, qty: 2, price: 40, fee: 1, currency: "EUR", investment_activity_label: "Other",
          extra: { "local" => { "origin" => "reviewed" }, "trade_republic" => { "isin" => security.ticker,
            "event_id" => event_id, "executed_at" => event[:timestamp], "fees" => "1.00", "taxes" => "0.00" } }))
    end

    def historical_holding(wallet, provider, security)
      wallet.holdings.create!(security: security, provider_security: security, account_provider: provider.account_provider,
        external_id: "historical-#{security.ticker}", date: Date.current - 1, currency: "EUR", qty: 2, price: 40, amount: 80)
    end

    def position(security, listing = nil)
      { isin: security.ticker, name: security.name, symbol: listing&.ticker, exchange_slug: listing && "XETR",
        quantity: "2", price: "40", price_currency: "EUR", price_source: "ticker", price_observed_at: 1.hour.ago.iso8601 }
    end

    def execution(id, security, listing = nil)
      { id: id, timestamp: "2026-11-27T15:00:00.123456Z", category: "orderExecution", eventType: "TRADE_EXECUTED",
        detail: { isin: security.ticker, name: security.name, symbol: listing&.ticker, exchange_slug: listing && "XETR",
          quantity: "2", price: "40", amount: "81", currency: "EUR", fees: "1.00", taxes: "0" } }
    end

    def prepare_publication(positions:, events: [])
      @portfolio.update!(raw_positions_payload: positions, raw_timeline_payload: events,
        holdings_snapshot_complete: true, last_positions_sync: 1.hour.ago)
    end

    def publish
      TradeRepublicAccount::Processor.new(@portfolio.reload, exchange_securities: {}).process
    end

    def assert_rematch_refused
      before = financial_state(@wallet)
      sibling_before = financial_state(@sibling)
      travel 1.minute

      error = assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) { publish }
      assert_match(/protected.*ISIN rematch.*#{@isin.ticker}/i, error.message)
      assert_equal before, financial_state(@wallet)
      assert_equal sibling_before, financial_state(@sibling)
    end

    def financial_state(wallet)
      rows = [ wallet.entries, wallet.trades, wallet.valuations, wallet.holdings, wallet.balances ]
      [ wallet.reload.attributes, rows.map { |scope| scope.order(:id).map(&:attributes) } ]
    end
end
