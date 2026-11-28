require "test_helper"
require "support/coinbase_roster_fixture"

class CoinbaseIntegrityRegressionTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item = CoinbaseItem.create!(family: @family, name: "Coinbase integrity fixture", api_key: "k", api_secret: "s")
  end

  test "an accepted post-anchor same-day sale cannot be moved before an accepted buy" do
    travel_to Time.zone.parse("2026-11-27 18:00:00") do
      link_wallet("ETH")
      receive = row("opening", "receive", "2", at: 1.day.ago)
      snapshot([ receive ], "2")
      assert_equal "unknown_original_transfer_cost", processor.process.reason
      origin = @account.holdings.find_by!(date: Date.current)
      origin.set_manual_cost_basis!(100)
      anchor = processor.preview_manual_basis_anchor(current_holding_id: origin.id)
      processor.process(current_holding_id: origin.id, manual_basis_anchor: anchor)

      travel 1.day
      buy = priced("buy", "buy", "1", "299", "300", at: 3.minutes.ago)
      sale = priced("sale", "sell", "-1", "401", "400", at: 2.minutes.ago)
      snapshot([ sale, receive, buy ], "2")
      assert_equal "166.6667".to_d, processor.process.basis
      accepted = entry("sale")
      assert_equal sale, accepted.entryable.extra.dig("coinbase", "raw")
      assert_no_changes -> { financial_state } do
        assert_equal "166.6667".to_d, processor.process.basis
      end

      revised = sale.merge("created_at" => 4.minutes.ago.iso8601)
      assert_equal accepted.date, Time.iso8601(revised.fetch("created_at")).in_time_zone.to_date
      snapshot([ revised, receive, buy ], "2")
      assert_no_changes -> { financial_state } do
        assert_raises(CoinbaseAccount::ActivityWriter::Conflict) { processor.process }
      end
      assert_equal sale, accepted.reload.entryable.extra.dig("coinbase", "raw")

      snapshot([ sale, receive, buy ], "2")
      assert_no_changes -> { financial_state } do
        assert_equal "166.6667".to_d, processor.process.basis
      end
    end
  end

  test "a stronger modern row cannot rewrite already accepted legacy activity during sync" do
    link_wallet("ETH")
    at = 1.day.ago
    order = priced("order", "buy", "1", "99", "100", at:)
    legacy = order.except("buy").merge(order.fetch("buy"))
    snapshot([], "1", buys: [ legacy ])
    assert_equal 100.to_d, processor.process.basis
    native = @account.entries.find_by!(external_id: "coinbase_buy_order")
    assert_equal legacy, native.entryable.extra.dig("coinbase", "raw")
    assert_no_changes -> { financial_state } do
      assert_equal 100.to_d, processor.process.basis
    end

    modern = priced("modern", "buy", "1", "99", "100", at:)
    modern.fetch("buy")["id"] = "order"
    snapshot([ modern ], "1", buys: [ legacy ])
    assert_no_changes -> { financial_state } do
      assert_raises(CoinbaseAccount::ActivityWriter::Conflict) { processor.process }
    end
  end

  test "accepted order-keyed trade resolves its wallet transaction even if the optional alias disappears" do
    link_wallet("BTC")
    at = 1.day.ago
    native = old_order_trade(at)
    modern = priced("modern", "buy", "1", "99", "100", at:)
    snapshot([ modern ], "1", buys: [ linked_order(modern) ])
    assert_equal 100.to_d, processor.process.basis
    assert_equal "modern", native.reload.entryable.extra.dig("coinbase", "transaction_id")
    assert_equal [ native.id ], @account.entries.ids

    snapshot([ modern ], "1")
    assert_no_changes -> { financial_state } do
      assert_equal 100.to_d, processor.process.basis
    end
    revised = modern.merge("created_at" => (at + 1.second).iso8601)
    snapshot([ revised ], "1")
    assert_no_changes -> { financial_state } do
      assert_raises(CoinbaseAccount::ActivityWriter::Conflict) { processor.process }
    end
  end

  test "a first admission refuses an unmatched old order before writing and accepts the reverse explicit link" do
    link_wallet("BTC")
    at = 1.day.ago
    native = old_order_trade(at)
    @account.holdings.create!(security: @security, account_provider: @link, date: Date.current,
      external_id: "coinbase_#{@wallet.account_id}_#{Date.current}", qty: 1, price: 400, amount: 400, currency: "EUR",
      cost_basis: 42, cost_basis_source: "calculated")
    # Deliberately do not make economics and time a usable identity predicate.
    modern = priced("modern", "buy", "1", "99", "100", at: at + 1.hour)
    snapshot([ modern ], "1")
    assert_no_changes -> { financial_state } do
      error = assert_raises(CoinbaseAccount::ActivityWriter::Conflict) { processor.process }
      assert_match(/unmatched legacy order/i, error.message)
    end

    modern = priced("modern", "buy", "1", "99", "100", at:)
    snapshot([ modern ], "1", buys: [ linked_order(modern) ])
    assert_equal 100.to_d, processor.process.basis
    assert_equal [ native.id ], @account.entries.ids
  end

  test "complete refresh refuses to drop offsetting accepted ETH and ETH2 pairs" do
    link_wallet("ETH")
    at = 2.days.ago
    buy = priced("buy", "buy", "2", "199", "200", at: at - 1.day)
    out = row("stake-out", "staking_transfer", "-1", at:)
    inbound = row("stake-in", "staking_transfer", "1", at: at + 1.second, wallet: "staked", asset: "ETH2")
    back = row("unstake-out", "unstaking_transfer", "-1", at: at + 1.hour, wallet: "staked", asset: "ETH2")
    returned = row("unstake-in", "unstaking_transfer", "1", at: at + 1.hour + 1.second)
    wallets = [ wallet_balance(@wallet.account_id, "2", "ETH"), wallet_balance("staked", "0", "ETH2") ]
    rows = [ buy, out, inbound, back, returned ]
    @security.prices.create!(date: Date.current, price: 200, currency: "EUR")
    with_complete_refresh(wallets, rows) do |refresh, cache_only|
      assert_equal 5, @account.entries.count
      assert_equal({ "wallet_id" => "staked", "transaction_id" => "stake-in" }, entry("stake-out").entryable.extra.dig("coinbase", "pair"))
      assert_equal 100.to_d, @account.holdings.find_by!(date: Date.current).cost_basis

      assert_refused_refresh(refresh, wallets, [ buy ], /accepted.*completed/i)
      assert_refused_refresh(cache_only, wallets, [ buy ], /accepted.*completed/i)
      assert_no_changes -> { financial_state } do
        refresh.call(wallets, rows.reverse)
      end
    end
  end

  test "complete refresh refuses a status regression for an accepted wallet transaction" do
    link_wallet("BTC")
    at = 2.days.ago
    buy = priced("buy", "buy", "2", "199", "200", at:)
    sale = priced("sale", "sell", "-1", "151", "150", at: at + 1.day)
    wallets = [ wallet_balance(@wallet.account_id, "1", "BTC").merge("native_balance" => money("400")) ]
    with_complete_refresh(wallets, [ buy, sale ]) do |refresh, cache_only|
      assert_equal 2, @account.entries.count
      revised_wallets = [ wallets.first.merge("balance" => money("2", "BTC")) ]
      %w[pending canceled].each do |status|
        rows = [ buy, sale.merge("status" => status) ]
        assert_refused_refresh(refresh, revised_wallets, rows, /accepted.*completed/i)
        assert_refused_refresh(cache_only, revised_wallets, rows, /accepted.*completed/i)
      end
    end
  end

  test "an entirely empty complete refresh cannot erase accepted wallet transactions" do
    link_wallet("BTC")
    at = 2.days.ago
    buy = priced("buy", "buy", "1", "99", "100", at:)
    sale = priced("sale", "sell", "-1", "151", "150", at: at + 1.day)
    wallets = [ wallet_balance(@wallet.account_id, "0", "BTC").merge("native_balance" => money("0")) ]
    with_complete_refresh(wallets, [ buy, sale ]) do |refresh, cache_only|
      assert_equal [ "coinbase_txn_buy", "coinbase_txn_sale" ], @account.entries.order(:external_id).pluck(:external_id)
      assert_refused_refresh(refresh, wallets, [], /accepted.*completed/i)
      assert_refused_refresh(cache_only, wallets, [], /accepted.*completed/i)
    end
  end

  test "authoritative foreign fee amount and unit cannot change behind the same unverified projection" do
    link_wallet("BTC")
    at = 2.days.ago
    buy = priced("buy", "buy", "2", "199", "200", at:)
    sale = priced("sale", "sell", "-1", "151", "150", at: at + 1.day)
    sale.fetch("sell").merge!("id" => "order-alias", "fee" => money("0.1", "BTC"))
    wallets = [ wallet_balance(@wallet.account_id, "1", "BTC").merge("native_balance" => money("400")) ]
    with_complete_refresh(wallets, [ buy, sale ]) do |refresh, cache_only|
      trade = entry("sale").entryable
      original = trade.extra.fetch("coinbase")
      assert_equal [ 0.to_d, "different_currency", false ],
        [ trade.fee, original.fetch("fee_status"), original.dig("accepted_facts_v1", "verified_settlement") ]

      equivalent = sale.merge("description" => "Changed display text",
        "sell" => sale.fetch("sell").except("id").merge("fee" => money("0.1000", "BTC").merge("display" => "optional")))
      assert_no_changes -> { financial_state } do
        refresh.call(wallets, [ buy, equivalent ])
      end

      [ money("0.2", "BTC"), money("0.1", "USD") ].each do |fee|
        revised = sale.merge("sell" => sale.fetch("sell").merge("fee" => fee))
        assert_refused_refresh(refresh, wallets, [ buy, revised ], /accepted.*settlement evidence/i)
        assert_refused_refresh(cache_only, wallets, [ buy, revised ], /accepted.*settlement evidence/i)
      end
      assert_equal original, trade.reload.extra.fetch("coinbase")
    end
  end

  test "ordinary BTC sync closes cold exact FX before publishing unanchored full replay" do
    with_cold_btc do |syncer, date|
      request = stub_request(:get, fx_url(date)).to_return do
        assert_equal 1.to_d, @wallet.reload.current_balance
        assert_not @account.entries.exists?(external_id: "coinbase_txn_foreign")
        { body: [ { date: date.iso8601, base: "USD", quote: "EUR", rate: 0.8 } ].to_json }
      end
      @item.expects(:schedule_account_syncs).with(has_entry(account_ids: [ @account.id ])).returns([])
      exchange_rate_provider("frankfurter") { syncer.perform_sync(fixture_sync) }

      assert_requested request, times: 1
      assert_equal 0.8.to_d, ExchangeRate.find_by!(from_currency: "USD", to_currency: "EUR", date:).rate
      assert_equal 90.8.to_d, @account.holdings.find_by!(date: Date.current).cost_basis
      assert_equal [ "USD", 102.to_d, 1.to_d ], [ entry("foreign").currency, entry("foreign").amount, entry("foreign").entryable.fee ]
    end
  end

  test "ordinary BTC sync refuses future-only and unavailable FX without publishing any part of the snapshot" do
    with_cold_btc do |syncer, date|
      future = stub_request(:get, fx_url(date)).to_return(body: [ { date: (date + 1).iso8601, base: "USD", quote: "EUR", rate: 0.99 } ].to_json)
      @item.expects(:schedule_account_syncs).never
      assert_no_changes -> { snapshot_state(date) } do
        exchange_rate_provider("frankfurter") do
          error = assert_raises(CoinbaseAccount::BasisProjector::MissingSettlementFx) { syncer.perform_sync(fixture_sync) }
          assert_match(/USD\/EUR on #{date}/, error.message)
        end
      end
      assert_requested future, times: 1

      ExchangeRate.stubs(:provider).returns(nil)
      assert_no_changes -> { snapshot_state(date) } do
        assert_raises(CoinbaseAccount::BasisProjector::MissingSettlementFx) { syncer.perform_sync(fixture_sync) }
      end
      assert_requested future, times: 1
    end
  end

  test "known zero fee needs review when admitted evidence said fee unknown" do
    link_wallet("ETH")
    at = 1.day.ago
    original = row("buy", "buy", "1", at:).merge("buy" => { "id" => "order", "total" => money("100"), "unit_price" => money("100") },
      "native_amount" => money("100"))
    snapshot([ original ], "1")
    processor.process
    assert_equal "unknown", entry("buy").entryable.extra.dig("coinbase", "fee_status")
    equivalent = original.merge("description" => "A different display label")
    snapshot([ equivalent ], "1")
    assert_no_changes -> { financial_state } do
      processor.process
    end

    verified = original.merge("buy" => original.fetch("buy").merge("fee" => money("0")))
    snapshot([ verified ], "1")
    assert_no_changes -> { financial_state } do
      assert_raises(CoinbaseAccount::ActivityWriter::Conflict) { processor.process }
    end
  end

  test "only exclusive BTC ETH and SOL links enable specialized Coinbase replay" do
    %w[BTC ETH SOL].each do |asset|
      link_wallet(asset)
      assert @account.reload.exclusive_coinbase_crypto_wallet?, asset
    end

    link_wallet("DOGE")
    refute @account.reload.exclusive_coinbase_crypto_wallet?
  end

  test "funded DOGE and mixed wallets retain ordinary replay and their calculated basis" do
    %w[DOGE ETH].each do |asset|
      link_wallet(asset)
      if asset == "ETH"
        item = SimplefinItem.create!(family: @family, name: "Mixed fixture", access_url: "https://example.com/test_access")
        other = item.simplefin_accounts.create!(name: "Mixed fixture", account_id: "mixed", currency: "EUR", current_balance: 1, account_type: "depository")
        AccountProvider.create!(account: @account, provider: other)
      end
      snapshot([], "2")
      holding = @account.holdings.create!(security: @security, account_provider: @link, date: Date.current,
        external_id: "coinbase_#{@wallet.account_id}_#{Date.current}", qty: 2, price: 200, amount: 400, currency: "EUR",
        cost_basis: 55, cost_basis_source: "calculated")
      old = @account.entries.create!(date: Date.current, name: "Existing wallet buy", amount: 150, currency: "EUR",
        external_id: "coinbase_txn_old", source: "coinbase",
        entryable: Trade.new(security: @security, qty: 2, price: 75, currency: "EUR", investment_activity_label: "Buy"))
      snapshot([ priced("old", "buy", "2", "150", "151", at: 1.minute.ago) ], "2")

      refute @account.reload.exclusive_coinbase_crypto_wallet?, asset
      calculated = Holding::ForwardCalculator.new(@account).calculate.find { |h| h.date == Date.current }
      assert_equal 75.to_d, calculated.cost_basis, asset
      balance = Balance::ReverseCalculator.new(@account).calculate.find { |b| b.date == Date.current }
      assert_equal 150.to_d, balance.cash_outflows, asset
      assert_no_changes -> { [ old.reload.attributes, old.entryable.attributes, @account.entries.count ] } do
        processor.process
      end
      assert_equal [ 55.to_d, "calculated" ], holding.reload.attributes.values_at("cost_basis", "cost_basis_source"), asset
    end
  end

  test "an incoming ETH reference value is not an unrealized gain while a verified buy has economic gain" do
    link_wallet("ETH")
    receive = row("receive", "receive", "1", at: 2.days.ago)
    buy = priced("buy", "buy", "1", "99", "100", at: 1.day.ago)
    snapshot([ receive, buy ], "2")
    processor.process
    @security.prices.create!(date: Date.current, price: 160, currency: "EUR")
    assert_equal 60.to_d, entry("buy").entryable.unrealized_gain_loss.value.amount
    inbound = entry("receive").entryable
    assert inbound.price.zero?
    assert_equal "unknown_original_transfer_cost", inbound.extra.dig("coinbase", "basis_reason")
    assert_nil inbound.unrealized_gain_loss
  end

  test "even verified sale proceeds cannot borrow a prior Coinbase manual holding for realized gains" do
    link_wallet("ETH")
    @account.holdings.create!(security: @security, date: 2.days.ago.to_date, qty: 2, price: 150, amount: 300, currency: "EUR",
      cost_basis: 100, cost_basis_source: "manual", cost_basis_locked: true)
    receive = row("receive", "receive", "2", at: 2.days.ago)
    sale = priced("sale", "sell", "-1", "151", "150", at: 1.day.ago)
    snapshot([ receive, sale ], "1")
    processor.process
    disposal = entry("sale").entryable
    assert_equal "explicit", disposal.extra.dig("coinbase", "fee_status")
    assert_nil disposal.realized_gain_loss
  end

  test "ETH and ETH2 pair legs remain in quantity history but are not price candidates" do
    link_wallet("ETH")
    at = 1.day.ago.change(hour: 12)
    receive = row("receive", "receive", "2", at: at - 1.day)
    out = row("eth_out", "staking_transfer", "-1", at:)
    inbound = row("eth2_in", "staking_transfer", "1", at: at + 1.second, wallet: "staked", asset: "ETH2")
    snapshot([ inbound, receive, out ], "2", wallets: [ wallet_balance(@wallet.account_id, "1", "ETH"), wallet_balance("staked", "1", "ETH2") ])
    processor.process

    cache = Holding::PortfolioCache.new(@account)
    day = out.fetch("created_at").to_date
    assert_equal %w[coinbase_txn_eth_out coinbase_txn_staked:eth2_in], cache.get_trades(date: day).map(&:external_id).sort
    assert_equal [ -1, 1 ], cache.get_trades(date: day).map { |e| e.entryable.qty }.sort
    assert_nil cache.get_price(@security.id, day)
    assert_nil cache.get_price(@security.id, receive.fetch("created_at").to_date, source: "trade")

    @security.prices.create!(date: day, price: 160, currency: "EUR")
    cache = Holding::PortfolioCache.new(@account)
    assert_equal 160.to_d, cache.get_price(@security.id, day).price
    assert_nil cache.get_price(@security.id, day, source: "trade")
    holding = Holding::ForwardCalculator.new(@account).calculate.find { |h| h.date == day }
    assert_equal [ 2.to_d, 320.to_d ], [ holding.qty, holding.amount ]
  end

  private
    def with_complete_refresh(wallets, rows)
      @item.stubs(:schedule_account_syncs).returns([])
      stage_provider(wallets, rows)
      @item.import_latest_coinbase_data(admitted_roster: roster_fixture.roster)
      refresh = ->(listing, transactions) do
        stage_provider(listing, transactions)
        CoinbaseItem::Syncer.new(@item).perform_sync(fixture_sync)
      end
      cache_only = ->(listing, transactions) do
        stage_provider(listing, transactions)
        @item.import_latest_coinbase_data
      end
      refresh.call(wallets, rows)
      yield refresh, cache_only
    end

    def roster_fixture
      @roster_fixture ||= CoinbaseRosterFixture.new(@item, primary: @wallet, legacy_eth2_id: "staked", sibling_status: :disabled)
    end

    def stage_provider(wallets, transactions)
      provider = stub("Coinbase wallet provider")
      @item.stubs(:coinbase_provider).returns(provider)
      provider.stubs(:get_spot_price).with("#{@wallet.currency}-EUR").returns(money("200"))
      listing = roster_fixture.listing(wallets)
      provider.stubs(:get_accounts).returns(listing)
      listing.each do |wallet|
        id = wallet.fetch("id")
        data = transactions.select { |row| row.fetch("source_wallet_id") == id }
        provider.stubs(:get_transactions).with(id, limit: nil, budget: anything)
          .returns(data.map { |row| row.except("source_wallet_id", "source_currency") })
      end
    end

    def assert_refused_refresh(refresh, wallets, rows, reason)
      assert_no_changes -> { snapshot_state } do
        error = assert_raises(CoinbaseAccount::ActivityWriter::Conflict) { refresh.call(wallets, rows) }
        assert_match reason, error.message
      end
    end

    def old_order_trade(at)
      @account.entries.create!(date: at.to_date, name: "Original Coinbase order", amount: 100, currency: "EUR",
        external_id: "coinbase_buy_order", source: "coinbase",
        entryable: Trade.new(security: @security, qty: 1, price: 99, fee: 1, currency: "EUR", investment_activity_label: "Buy"))
    end

    def linked_order(modern)
      modern.except("buy").merge(modern.fetch("buy"), "id" => "order", "transaction" => { "id" => "modern" })
    end

    def with_cold_btc
      travel_to Time.zone.parse("2026-11-28 18:00:00") do
        link_wallet("BTC")
        at = 1.day.ago
        domestic = priced("domestic", "buy", "1", "99", "100", at: at - 1.day)
        snapshot([ domestic ], "1")
        assert_equal 100.to_d, processor.process.basis
        foreign = row("foreign", "buy", "1", at:).merge("buy" => {
          "subtotal" => money("101", "USD"), "total" => money("102", "USD"), "fee" => money("1", "USD")
        })
        date = at.to_date
        ExchangeRate.where(from_currency: "USD", to_currency: "EUR", date: date..(date + 1)).delete_all
        stage_provider([ wallet_balance(@wallet.account_id, "2", "BTC").merge("native_balance" => money("430")) ], [ domestic, foreign ])
        yield CoinbaseItem::Syncer.new(@item), date
      end
    end

    def exchange_rate_provider(value, &block)
      ClimateControl.modify("EXCHANGE_RATE_PROVIDER" => value, "FRANKFURTER_URL" => nil, &block)
    end

    def fx_url(date) = "https://api.frankfurter.dev/v2/rates?base=USD&quotes=EUR&from=#{date}&to=#{date}"

    def fixture_sync = Struct.new(:window_start_date, :window_end_date).new

    def snapshot_state(date = nil)
      [ @item.reload.attributes, @item.coinbase_accounts.order(:id).map(&:attributes),
        roster_fixture.primaries.values.map { |wallet| financial_state(wallet.account, wallet) },
        date && ExchangeRate.where(from_currency: "USD", to_currency: "EUR", date: date..(date + 1)).order(:date).map(&:attributes) ]
    end

    def link_wallet(asset)
      @wallet, @account, @link, @security = create_wallet_link(asset)
    end

    def create_wallet_link(asset)
      wallet = @item.coinbase_accounts.create!(name: asset, account_id: "fixture_#{asset}", currency: asset)
      account = Account.create!(family: @family, name: "Wallet #{asset}", balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "exchange"))
      link = AccountProvider.create!(account: account, provider: wallet)
      security = Security.create!(ticker: "CRYPTO:#{asset}", exchange_operating_mic: "XCBS", offline: true)
      [ wallet, account, link, security ]
    end

    def processor = CoinbaseAccount::Processor.new(@wallet.reload)

    def entry(id) = @account.entries.find_by!(external_id: "coinbase_txn_#{id}")

    def financial_state(account = @account, wallet = @wallet)
      [ account.reload.attributes, account.holdings.order(:id).map(&:attributes), account.balances.order(:id).map(&:attributes),
        account.entries.order(:id).includes(:entryable).map { |e| [ e.attributes, e.entryable.attributes ] },
        wallet.reload.raw_transactions_payload&.fetch("manual_basis_anchor_v1", nil) ]
    end

    def money(amount, currency = "EUR") = { "amount" => amount, "currency" => currency }

    def wallet_balance(id, qty, asset) = { "id" => id, "balance" => money(qty, asset) }

    def snapshot(rows, quantity, buys: [], wallets: [ wallet_balance(@wallet.account_id, quantity, @wallet.currency) ])
      @wallet.update!(current_balance: quantity, raw_payload: { "native_balance" => money("400") })
      if @account.reload.exclusive_coinbase_crypto_wallet?
        roster_fixture.cache!(@wallet, listing: roster_fixture.listing(wallets), rows: rows, buys: buys)
        # Multi-source wallets cannot use the primary's native balance as a mark.
        if @wallet.currency != "BTC"
          spot = quantity.to_d.positive? ? 400.to_d / quantity.to_d : 0.to_d
          CoinbaseItem.any_instance.stubs(:coinbase_provider).returns(stub(get_spot_price: money(spot.to_s("F"))))
        end
      else
        @wallet.update!(raw_transactions_payload: { "transactions" => rows, "buys" => buys, "source_wallets" => wallets })
      end
    end

    def row(id, type, quantity, at:, wallet: @wallet.account_id, asset: @wallet.currency)
      { "id" => id, "type" => type, "status" => "completed", "created_at" => at.iso8601,
        "source_wallet_id" => wallet, "source_currency" => asset, "amount" => money(quantity, asset), "native_amount" => money("8.74") }
    end

    def priced(id, type, quantity, subtotal, total, at:)
      row(id, type, quantity, at:).merge(type => { "subtotal" => money(subtotal), "total" => money(total), "fee" => money("1") })
    end
end
