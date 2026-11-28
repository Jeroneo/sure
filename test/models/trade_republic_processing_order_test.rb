require "test_helper"

class TradeRepublicProcessingOrderTest < ActiveSupport::TestCase
  setup do
    @item = trade_republic_items(:configured_item)
    @item.trade_republic_accounts.destroy_all
    @portfolio_wallet = @item.family.accounts.create!(name: "Phase portfolio", balance: 0, currency: "EUR", accountable: Investment.new)
    @crypto_wallet = @item.family.accounts.create!(name: "Phase crypto", balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "exchange"))
    @portfolio = @item.trade_republic_accounts.create!(name: "Portfolio", kind: :portfolio, trade_republic_account_id: "phase-portfolio", currency: "EUR", holdings_snapshot_complete: true)
    @crypto = @item.trade_republic_accounts.create!(name: "Crypto", kind: :crypto, trade_republic_account_id: "phase-crypto", currency: "EUR")
    @portfolio.ensure_account_provider!(@portfolio_wallet)
    @crypto.ensure_account_provider!(@crypto_wallet)
  end

  test "both activity reconciliation phases finish before either valuation is published" do
    processed = []
    published = []
    TradeRepublicAccount::Processor.any_instance.expects(:process_activities).twice.with do |provider, _|
      processed << provider.id
      true
    end
    owner = self
    materializer = Object.new
    materializer.define_singleton_method(:each_market_data_account) { |pending_trades:| owner.assert_empty processed }
    materializer.define_singleton_method(:materialize_balances) do |&activities|
      activities.call
      owner.assert_equal 2, processed.size
      published << true
    end
    TradeRepublicAccount::BalanceMaterializer.expects(:new).with(@portfolio_wallet).returns(materializer)

    TradeRepublicAccount::Processor.new(@portfolio).process

    assert_equal [ @portfolio.id, @crypto.id ], processed
    assert_equal 1, published.size
  end

  test "item processing leaves Cash and the position wallets unchanged when the split is mixed" do
    prepare_item_refresh
    @portfolio_wallet.update!(plaid_account_id: plaid_accounts(:one).id)

    assert_item_refresh_refused(/requires dedicated linked accounts/)
  end

  test "item processing leaves Cash and the position wallets unchanged when a mark is missing" do
    prepare_item_refresh(crypto_price: nil)

    assert_item_refresh_refused(/No usable mark for positive Trade Republic position/)
  end

  test "a routed crypto trade type collision aborts both position wallets and Cash" do
    prepare_item_refresh
    collide_trade(@crypto_wallet, "phase-crypto")

    error = assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) do
      TradeRepublicAccount::Processor.new(@portfolio).process
    end
    assert_match(/different entryable type/, error.message)
    assert_item_refresh_refused(/different entryable type/)
  end

  test "a routed crypto trade write exception rolls back the earlier Portfolio trade" do
    prepare_item_refresh
    fault_fired = false
    suite = self
    crypto_id = @crypto_wallet.id
    portfolio = @portfolio_wallet
    fault = ->(entry) do
      next unless entry.account_id == crypto_id && entry.external_id == "trade_republic_event_phase-crypto"

      suite.assert portfolio.entries.exists?(external_id: "trade_republic_event_phase-stock", entryable_type: "Trade")
      fault_fired = true
      raise ActiveRecord::RecordNotSaved, "synthetic crypto write failure"
    end
    Entry.set_callback(:save, :before, fault)

    assert_item_refresh_refused(/synthetic crypto write failure/)
    assert fault_fired
  ensure
    Entry.skip_callback(:save, :before, fault) if fault
  end

  test "a failed non-group Portfolio prerequisite cannot advance Cash" do
    prepare_item_refresh
    @crypto_wallet.disable!
    @portfolio_wallet.update!(plaid_account_id: plaid_accounts(:one).id)
    collide_trade(@portfolio_wallet, "phase-stock")
    assert_empty TradeRepublicAccount::Processor.new(@portfolio).position_group
    before = [ @portfolio_wallet, @crypto_wallet, @cash_wallet ].map { |wallet| financial_state(wallet) }

    results = @item.process_accounts

    assert_equal [ @portfolio.id ], results.pluck(:trade_republic_account_id)
    assert_equal false, results.sole[:success]
    assert_match(/different entryable type/, results.sole[:error])
    assert_equal before, [ @portfolio_wallet, @crypto_wallet, @cash_wallet ].map { |wallet| financial_state(wallet) }
  end

  test "mixed Portfolio refuses an unverified quote instead of anchoring an incomplete value" do
    prepare_item_refresh
    @crypto_wallet.disable!
    @portfolio_wallet.update!(plaid_account_id: plaid_accounts(:one).id)
    rows = @portfolio.reload.raw_positions_payload
    unverified = rows.deep_dup
    unverified.last["price_currency"] = nil
    @portfolio.update!(current_balance: nil, raw_positions_payload: unverified)
    wallets = [ @portfolio_wallet, @crypto_wallet, @cash_wallet ]
    before = wallets.map { |wallet| financial_state(wallet) }

    results = @item.process_accounts

    assert_equal [ false ], results.pluck(:success), results.inspect
    assert_match(/No complete Trade Republic valuation/, results.sole[:error])
    assert_equal before, wallets.map { |wallet| financial_state(wallet) }

    @portfolio.update!(raw_positions_payload: rows)
    results = @item.process_accounts
    assert_equal [ true, true ], results.pluck(:success), results.inspect
    assert_equal rows.sum { |row| row.fetch("quantity").to_d * row.fetch("price").to_d }, @portfolio_wallet.reload.balance
    assert_equal 500, @cash_wallet.reload.balance
  end

  test "Cash settlement collision rolls back the already prepared positions publication" do
    prepare_item_refresh
    security = @portfolio_wallet.holdings.sole.security
    @cash_wallet.entries.create!(date: Date.current, currency: "EUR", amount: 19, name: "Wrong settlement type",
      source: "trade_republic", external_id: "trade_republic_event_phase-crypto",
      entryable: Trade.new(security: security, qty: 1, currency: "EUR", price: 19))
    wallets = [ @portfolio_wallet, @crypto_wallet, @cash_wallet ]
    before = wallets.map { |wallet| financial_state(wallet) }
    before_publication = position_publications

    results = @item.process_accounts

    assert_equal [ false, false ], results.pluck(:success)
    assert results.all? { |result| result[:error].include?("different entryable type") }, results.inspect
    assert_equal before, wallets.map { |wallet| financial_state(wallet) }
    assert_equal before_publication, position_publications
  end

  test "split cash reconciliation only removes the eligible duplicate and preserves exact protected rows" do
    prepare_item_refresh
    cases = { "excluded" => { excluded: true }, "edited" => { user_modified: true }, "locked-import" => { import_locked: true },
      "locked-entry" => { locked_attributes: { name: 2.days.ago } }, "locked-transaction" => {}, "eligible" => {}, "unbooked" => {} }
    legacy = cases.to_h do |id, attrs|
      transaction = Transaction.new(locked_attributes: id == "locked-transaction" ? { notes: 2.days.ago } : {})
      [ id, @portfolio_wallet.entries.create!(date: Date.current, currency: "EUR", amount: -12, name: "Legacy #{id}",
        source: "trade_republic", external_id: "trade_republic_event_#{id}", entryable: transaction, **attrs) ]
    end
    @cash.update!(raw_timeline_payload: cases.keys.map do |id|
      { id: id, timestamp: 1.hour.ago.iso8601, category: "PAYMENT_RECEIVED", eventType: "PAYMENT_INBOUND",
        detail: { amount: id == "unbooked" ? nil : "12", currency: "EUR" } }
    end)
    preserved = legacy.except("eligible").transform_values { |entry| [ entry.attributes, entry.entryable.attributes ] }

    2.times do
      results = @item.process_accounts
      assert results.all? { |result| result[:success] }, results.inspect
      replacement = @cash_wallet.entries.find_by!(external_id: "trade_republic_event_eligible", entryable_type: "Transaction")
      assert_equal [ -12, "EUR", Date.current ], replacement.attributes.values_at("amount", "currency", "date")
      assert_not Entry.exists?(legacy.fetch("eligible").id)
      assert_not @cash_wallet.entries.exists?(external_id: "trade_republic_event_unbooked")
      assert_equal preserved, legacy.except("eligible").transform_values { |entry| [ entry.reload.attributes, entry.entryable.attributes ] }
    end
  end

  test "item processing publishes both position wallets before booking Cash settlements" do
    prepare_item_refresh

    results = @item.process_accounts

    assert_equal [ @portfolio.id, @crypto.id, @cash.id ], results.pluck(:trade_republic_account_id)
    assert_equal [ true, true, true ], results.pluck(:success), results.inspect
    assert_equal [ 50, 70 ], [ @portfolio_wallet.reload.balance, @crypto_wallet.reload.balance ]
    assert_equal [ 500, 500 ], @cash_wallet.reload.attributes.values_at("balance", "cash_balance")
    [ @portfolio_wallet, @crypto_wallet ].zip(%w[phase-stock phase-crypto]).each do |wallet, event_id|
      trade = wallet.entries.find_by!(external_id: "trade_republic_event_#{event_id}")
      assert_equal "Trade", trade.entryable_type
      counterpart = wallet.entries.find_by!(external_id: "trade_republic_settlement_#{event_id}")
      settlement = @cash_wallet.entries.find_by!(external_id: "trade_republic_event_#{event_id}")
      assert_equal counterpart.transaction, settlement.transaction.transfer.inflow_transaction
    end
  end

  private

    def collide_trade(wallet, event_id)
      wallet.entries.create!(date: Date.current, currency: "EUR", amount: 19, name: "Wrong execution type",
        source: "trade_republic", external_id: "trade_republic_event_#{event_id}", entryable: Transaction.new)
    end

    def prepare_item_refresh(crypto_price: 35)
      travel_to Time.utc(2026, 11, 27, 19)
      Setting.stubs(:enabled_securities_providers).returns([])
      ExchangeRate.stubs(:provider).returns(nil)
      @portfolio.update!(last_positions_sync: 2.hours.ago, raw_positions_payload: [
        position("US0378331005", 20), position("XF000BTC0017", 30)
      ])
      initial = @item.process_accounts
      assert_equal [ true, true ], initial.pluck(:success), initial.inspect
      assert_equal [ 40, 60 ], [ @portfolio_wallet.reload.balance, @crypto_wallet.reload.balance ]

      @cash_wallet = @item.family.accounts.create!(name: "Phase Cash", balance: 10, cash_balance: 0,
        currency: "EUR", accountable: Depository.new)
      @cash = @item.trade_republic_accounts.create!(name: "Cash", kind: :cash, currency: "EUR",
        trade_republic_account_id: "cash:phase-portfolio", current_balance: 500, cash_balance: 500)
      @cash.ensure_account_provider!(@cash_wallet)
      @cash_wallet.balances.create!(date: Date.yesterday, currency: "EUR", balance: 10, cash_balance: 0)
      @cash_wallet.entries.create!(date: Date.yesterday, currency: "EUR", amount: -10, name: "Opening deposit",
        entryable: Transaction.new)

      crypto_isin = crypto_price ? "XF000BTC0017" : "XF000ETH0019"
      @portfolio.reload.update!(last_positions_sync: 30.minutes.ago,
        raw_positions_payload: [ position("US0378331005", 25), position(crypto_isin, crypto_price) ],
        raw_timeline_payload: [ execution("phase-stock", "US0378331005"), execution("phase-crypto", crypto_isin) ])
    end

    def assert_item_refresh_refused(error)
      position_wallets = [ @portfolio_wallet, @crypto_wallet ]
      before_positions = position_wallets.map { |wallet| financial_state(wallet) }
      before_publication = position_publications
      before_cash = financial_state(@cash_wallet)

      results = @item.process_accounts

      [ @portfolio, @crypto ].each do |provider|
        result = results.find { |entry| entry[:trade_republic_account_id] == provider.id }
        assert_equal false, result.fetch(:success)
        assert_match error, result.fetch(:error)
      end
      assert_equal before_positions, position_wallets.map { |wallet| financial_state(wallet) }
      assert_equal before_publication, position_publications
      assert_equal [ 10, 0 ], @cash_wallet.reload.attributes.values_at("balance", "cash_balance")
      assert_equal before_cash, financial_state(@cash_wallet)
      assert_not_includes results.pluck(:trade_republic_account_id), @cash.id
    end

    def position_publications
      [ @portfolio, @crypto ].map { |provider| provider.reload.position_snapshot.slice("published_date", "published_positions") }
    end

    def financial_state(wallet)
      wallet.reload
      [ wallet.attributes, wallet.holdings.order(:id).map(&:attributes), wallet.balances.order(:id).map(&:attributes),
        wallet.entries.order(:id).map { |entry| [ entry.attributes, entry.entryable.attributes ] } ]
    end

    def position(isin, price)
      { isin: isin, quantity: "2", price: price&.to_s, price_currency: "EUR", price_source: "ticker",
        price_observed_at: 3.hours.ago.iso8601 }
    end

    def execution(id, isin)
      { id: id, timestamp: 1.hour.ago.iso8601, category: "orderExecution", eventType: "TRADING_TRADE_EXECUTED",
        detail: { isin: isin, quantity: "1", price: "19", amount: "19", signed_amount: -19, currency: "EUR" } }
    end
end
