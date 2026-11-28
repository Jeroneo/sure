require "test_helper"

class CoinbaseSettlementFxTest < ActiveSupport::TestCase
  ROSTER = { "fx-btc" => { "fx-btc" => "BTC" }, "fx-eth" => { "fx-eth" => "ETH", "fx-eth-base" => "ETH", "fx-eth2" => "ETH2" },
    "fx-sol" => { "fx-sol" => "SOL", "fx-sol-base" => "SOL" } }.freeze

  setup do
    travel_to Time.utc(2026, 11, 27, 18)
    @fx = Provider::Frankfurter.new
    @fx.stubs(:throttle_request)
    ExchangeRate.stubs(:provider).returns(@fx)
    @item = CoinbaseItem.create!(family: families(:dylan_family), name: "Exact settlement FX", api_key: "k", api_secret: "s")
    @links = ROSTER.keys.to_h do |primary|
      asset = ROSTER.fetch(primary).fetch(primary)
      wallet = @item.coinbase_accounts.create!(name: asset, account_id: primary, currency: asset, current_balance: 0)
      account = Account.create!(family: @item.family, name: asset, currency: "EUR", balance: 0, accountable: Crypto.new(subtype: "exchange"))
      AccountProvider.create!(account: account, provider: wallet)
      [ wallet, account ]
    end
    @wallet, @account = @links.find { |wallet, _| wallet.currency == "SOL" }
  end

  test "full item replay refuses a generic carried rate without exact provider evidence" do
    assert_carried_rate_refused
  end

  test "active manual anchor continuation refuses a generic carried rate without exact provider evidence" do
    assert_carried_rate_refused(opening: activate_anchor)
  end

  test "ordinary cold settlement stores detached exact proof and replays offline" do
    assert_exact_replay
  end

  test "liquidation and repurchase retain all accepted acquisition FX and refuse revised evidence" do
    older, sale_day, newer = Date.current - 3, Date.current - 2, Date.current - 1
    Security.find_or_create_by!(ticker: "SOLEUR", exchange_operating_mic: "BNCX")
    stage_source(0, [])
    @item.import_latest_coinbase_data(admitted_roster: ROSTER)
    buy = activity("first-buy", "buy", older.to_time(:utc) + 12.hours).merge(
      "buy" => { "subtotal" => money("100", "USD"), "total" => money("102", "USD"), "fee" => money("2", "USD") })
    sale = activity("full-sale", "sell", sale_day.to_time(:utc) + 12.hours, qty: "-1").merge(
      "sell" => { "subtotal" => money("160", "USD"), "total" => money("160", "USD"), "fee" => money("0", "USD") })
    repurchase = activity("new-buy", "buy", newer.to_time(:utc) + 12.hours).merge(
      "buy" => { "subtotal" => money("120", "USD"), "total" => money("120", "USD"), "fee" => money("0", "USD") })
    fx_range(older, older).to_return(body: [ quote(older, rate: 0.8) ].to_json)
    stage_source(1, [ buy ]).expects(:get_spot_price).with("SOL-EUR").returns(money("100").merge("base" => "SOL"))
    @item.expects(:schedule_account_syncs).returns([]).times(3)
    sync
    key = CoinbaseItem::FxImporter::EVIDENCE_KEY
    assert_equal [ exact_proof(older) ], @wallet.reload.raw_transactions_payload.fetch(key)

    stage_source(0, [ buy, sale ])
    sync
    assert_equal [ exact_proof(older) ], @wallet.reload.raw_transactions_payload.fetch(key)
    assert_equal 0, @account.holdings.find_by!(date: Date.current).qty

    fx_range(newer, newer).to_return(body: [ quote(newer, rate: 0.8) ].to_json)
    exact = fx_range(older, newer).to_return(body: [ quote(older, rate: 0.8), quote(newer, rate: 0.8) ].to_json)
    stage_source(1, [ buy, sale, repurchase ]).expects(:get_spot_price).with("SOL-EUR").returns(money("100").merge("base" => "SOL"))
    sync
    assert_equal [ exact_proof(older), exact_proof(newer) ], @wallet.reload.raw_transactions_payload.fetch(key)
    assert_requested exact, times: 1
    assert_equal 96, @account.holdings.find_by!(date: Date.current).cost_basis

    # The closed reader must not substitute the shared FX cache, even when
    # the positions it values are no longer open.
    [ older, newer ].each { |date| shared_rate(date).delete_all }
    security = @account.holdings.find_by!(date: Date.current).security
    assert_empty security.prices.where(date: [ older, newer ])
    security.update!(offline: false)
    provider = Provider::BinancePublic.new
    Security.any_instance.stubs(:price_data_provider).returns(provider)
    locked = false
    provider.expects(:fetch_security_prices).with(symbol: security.ticker, exchange_operating_mic: security.exchange_operating_mic,
      start_date: older, end_date: newer).returns(close_response(security, older => 110, newer => 120))
    exact = fx_range(older, newer).to_return do
      refute locked, "historical FX lookup must precede publication locks"
      { body: [ quote(older, rate: 0.8), quote(newer, rate: 0.8) ].to_json }
    end
    observer = ->(*args) { locked ||= args.last.fetch(:sql).match?(/FOR (UPDATE|SHARE|NO KEY UPDATE)/) }
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { history_materializer.materialize }
    assert locked
    assert_requested exact, times: 2 # one parent refresh and one closed replay
    assert_equal [ [ 1, 81.6.to_d ], [ 0, nil ], [ 1, 96 ] ],
      @account.holdings.where(date: older..newer).order(:date).pluck(:qty, :cost_basis)
    gains = @account.reload.balance_series(period: Period.custom(start_date: older, end_date: newer), interval: "1 day", view: :gains)
    assert_equal [ 28.4.to_d, 0.to_d, 24.to_d ], gains.values.map { |point| point.value&.amount }
    assert_empty shared_rate(older)

    # A valid-looking but changed rate cannot reprice an accepted history.
    payload = @wallet.reload.raw_transactions_payload
    changed = payload.fetch(key).map { |proof| proof["date"] == older.iso8601 ? proof.merge("rate" => "0.81") : proof }
    @wallet.update!(raw_transactions_payload: payload.merge(key => changed))
    locked = false
    provider.expects(:fetch_security_prices).returns(close_response(security, older => 115, newer => 125))
    assert_no_changes -> { [ published_state, security.prices.order(:id).map(&:attributes) ] } do
      error = assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) { history_materializer.materialize }
      assert_match(/settlement FX.*changed/, error.message)
    end
    @wallet.update!(raw_transactions_payload: payload)

    stage_source(1, [ buy, sale, repurchase ]).expects(:get_spot_price).with("SOL-EUR").returns(money("100").merge("base" => "SOL"))
    fx_range(older, newer).to_return(body: [ quote(older, rate: 0.81), quote(newer, rate: 0.8) ].to_json)
    assert_no_changes -> { published_state } do
      error = assert_raises(CoinbaseAccount::BasisProjector::ManualBasisConflict) { @item.import_latest_coinbase_data }
      assert_match(/settlement FX.*changed/, error.message)
    end
  end

  test "ordinary replay prices from exact proof without rewriting the carried rate" do
    assert_exact_replay(carried: seed_carried_rate(Date.current))
  end

  test "active manual anchor continuation prices from exact proof without rewriting the carried rate" do
    opening = activate_anchor
    travel 1.day
    assert_exact_replay(carried: seed_carried_rate(Date.current), opening: opening)
  end

  test "EUR-only full replay has no settlement FX dependency" do
    ExchangeRate.expects(:provider).never
    stage_sync(currency: "EUR")
    @item.expects(:schedule_account_syncs).returns([])

    sync

    assert_equal 102.to_d, @account.holdings.find_by!(date: Date.current).cost_basis
  end

  test "wrong pair, prior or future day, and nonpositive quotes cannot vouch for a cached rate" do
    date = Date.current
    cached = seed_carried_rate(date)
    importer = CoinbaseItem::FxImporter.new
    dependency = [ "USD", "EUR", date ]
    [ quote(date, base: "CHF"), quote(date, quote: "GBP"), quote(date - 1), quote(date + 1), quote(date, rate: 0) ].each_with_index do |wrong, index|
      request = fx_range(date, date).to_return(body: [ wrong ].to_json)
      error = assert_raises(CoinbaseAccount::BasisProjector::MissingSettlementFx) { importer.prepare([ dependency ]) }
      assert_equal "Coinbase missing exact historical settlement FX USD/EUR on #{date}", error.message
      assert_requested request, times: index + 1
      assert_equal cached, shared_rate(date).sole.attributes
    end
  end

  test "prepare and publish admit only unchanged rows validated by the same prepare" do
    date = Date.current
    importer = CoinbaseItem::FxImporter.new
    dependencies = [ [ "USD", "EUR", date ] ]
    request = fx_range(date, date).to_return(body: [ quote(date, rate: 0.8) ].to_json)
    rows = importer.prepare(dependencies)
    assert_requested request, times: 1
    assert_empty shared_rate(date)
    assert_empty importer.evidence_for(rows.map(&:dup))
    assert_raises(CoinbaseAccount::BasisProjector::MissingSettlementFx) { importer.publish!(dependencies, []) }

    proof = importer.evidence_for(rows)
    assert_equal [ exact_proof(date) ], proof
    proof.first.fetch("from_currency").replace("CAD")
    proof.first.fetch("rate").replace("0.99")
    assert_equal [ exact_proof(date) ], importer.evidence_for(rows)

    rows.first[:rate] = 0.7.to_d
    assert_empty importer.evidence_for(rows)
    assert_no_difference("ExchangeRate.count") do
      assert_raises(CoinbaseAccount::BasisProjector::MissingSettlementFx) { importer.publish!(dependencies, rows) }
    end
  end

  test "a failed later FX batch leaves no partial or stale verification" do
    date = Date.current
    older = date.prev_year
    importer = CoinbaseItem::FxImporter.new
    first = [ "USD", "EUR", date ]
    missing = [ "USD", "EUR", older ]
    exact = fx_range(date, date).to_return(body: [ quote(date, rate: 0.8) ].to_json)
    absent = fx_range(older, older).to_return(body: [].to_json)

    old_rows = importer.prepare([ first ])
    assert_equal [ exact_proof(date) ], importer.evidence_for(old_rows)
    assert_no_difference("ExchangeRate.count") do
      error = assert_raises(CoinbaseAccount::BasisProjector::MissingSettlementFx) { importer.prepare([ first, missing ]) }
      assert_includes error.message, "USD/EUR on #{older}"
      assert_empty importer.evidence_for(old_rows)
      assert_raises(CoinbaseAccount::BasisProjector::MissingSettlementFx) { importer.publish!([ first ], old_rows) }
    end
    assert_requested exact, times: 2
    assert_requested absent, times: 1
  end

  test "ambiguous or misbound wallet proof cannot be replaced by a generic rate during locked replay" do
    date = Date.current
    seed_carried_rate(date)
    stage_sync
    request = fx_range(date, date).to_return(body: [ quote(date, rate: 0.8) ].to_json)
    @item.expects(:schedule_account_syncs).returns([])
    sync
    assert_requested request, times: 1
    holding = @account.holdings.find_by!(date: date)

    payload = @wallet.reload.raw_transactions_payload
    key = CoinbaseItem::FxImporter::EVIDENCE_KEY
    proof = payload.fetch(key).sole
    invalid = [ nil, [ proof, proof ], [ proof.merge("source" => "generic") ],
      [ proof.merge("from_currency" => "GBP") ], [ proof.merge("to_currency" => "CAD") ],
      [ proof.merge("date" => (date - 1).iso8601) ], [ proof.merge("rate" => "NaN") ] ]
    ExchangeRate.expects(:provider).never
    invalid.each do |evidence|
      @wallet.update!(raw_transactions_payload: payload.merge(key => evidence))
      assert_no_changes -> { published_state } do
        assert_raises(CoinbaseAccount::BasisProjector::MissingSettlementFx) do
          CoinbaseAccount::Processor.new(@wallet).process(current_holding_id: holding.id)
        end
      end
    end
  end

  private
    def close_response(security, prices)
      data = prices.map do |date, price|
        Provider::SecurityConcept::Price.new(symbol: security.ticker, date: date, price: price, currency: "EUR",
          exchange_operating_mic: security.exchange_operating_mic)
      end
      Provider::Response.new(success?: true, data: data, error: nil)
    end

    def history_materializer
      CoinbaseAccount::PortfolioHistoryMaterializer.new(@account.reload, @wallet.reload)
    end

    def assert_exact_replay(carried: nil, opening: nil)
      date = Date.current
      stage_sync(opening: opening)
      locked = false
      request = fx_range(date, date).to_return do
        assert_not locked, "Frankfurter must be called before publication locks"
        assert_not @account.entries.exists?(external_id: "coinbase_txn_foreign-buy")
        { body: [ quote(date, rate: 0.8) ].to_json }
      end
      @item.expects(:schedule_account_syncs).returns([])
      observer = ->(_name, _start, _finish, _id, payload) { locked ||= payload.fetch(:sql).include?("FOR UPDATE") }
      ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { sync }

      assert locked, "the actual publication must take row locks"
      assert_requested request, times: 1
      key = CoinbaseItem::FxImporter::EVIDENCE_KEY
      assert_equal [ exact_proof(date) ], @wallet.reload.raw_transactions_payload.fetch(key)
      assert_equal carried, shared_rate(date).sole.attributes if carried
      assert_equal 0.8.to_d, shared_rate(date).sole.rate unless carried
      expected = opening ? 65.8.to_d : 81.6.to_d
      holding = @account.holdings.find_by!(date: date)
      assert_equal expected, holding.cost_basis
      entry = @account.entries.find_by!(external_id: "coinbase_txn_foreign-buy")
      assert_equal [ "USD", 102.to_d, 2.to_d ], [ entry.currency, entry.amount, entry.entryable.fee ]

      # A later generic import may revise or remove the shared cache. The
      # accepted wallet proof, not that cache, drives locked offline replay.
      shared_rate(date).delete_all
      ExchangeRate.expects(:provider).never
      result = CoinbaseAccount::Processor.new(@wallet).process(current_holding_id: holding.id)
      assert_equal expected, result.basis
      assert_equal CoinbaseAccount::BasisProjector::ANCHOR_ORIGIN, result.basis_origin if opening
      assert_empty shared_rate(date)
    end

    def exact_proof(date)
      { "source" => "frankfurter", "from_currency" => "USD", "to_currency" => "EUR", "date" => date.iso8601, "rate" => "0.8" }
    end

    def assert_carried_rate_refused(opening: nil)
      travel 1.day if opening
      date = Date.current
      carried = seed_carried_rate(date)
      request = fx_range(date, date).to_return(body: [ quote(date - 1) ].to_json)
      stage_sync(opening: opening)
      @item.expects(:schedule_account_syncs).never

      assert_no_changes -> { published_state } do
        error = assert_raises(CoinbaseAccount::BasisProjector::MissingSettlementFx) { sync }
        assert_includes error.message, "USD/EUR on #{date}"
      end
      assert_requested request, times: 1
      assert_equal carried, shared_rate(date).sole.attributes
    end

    def seed_carried_rate(date)
      assert_not shared_rate(date).exists?
      generic_request = fx_range(date - 5, date).to_return(body: [ quote(date - 1) ].to_json)
      ExchangeRate::Importer.new(exchange_rate_provider: @fx, from: "USD", to: "EUR", start_date: date, end_date: date)
        .import_provider_rates
      assert_requested generic_request, times: 1
      row = shared_rate(date).sole
      assert_equal [ date, 0.7.to_d ], [ row.date, row.rate ]
      row.attributes
    end

    def shared_rate(date)
      ExchangeRate.where(from_currency: "USD", to_currency: "EUR", date: date)
    end

    def activate_anchor
      opening = activity("opening", "receive", Time.current - 1.day).merge("native_amount" => money("8.74"))
      security = Security.find_or_create_by!(ticker: "SOLEUR", exchange_operating_mic: "BNCX")
      security.prices.create!(date: Date.current, price: 100, currency: "EUR", provisional: false)
      stage_source(1, [ opening ])
      @item.import_latest_coinbase_data(admitted_roster: ROSTER)
      processor = CoinbaseAccount::Processor.new(@wallet)
      assert_equal "unknown_original_transfer_cost", processor.process.reason
      holding = @account.holdings.find_by!(date: Date.current)
      holding.set_manual_cost_basis!(50)
      processor.process(current_holding_id: holding.id, manual_basis_anchor: processor.preview_manual_basis_anchor(current_holding_id: holding.id))
      assert_equal "calculated", holding.reload.cost_basis_source
      opening
    end

    def stage_sync(opening: nil, currency: "USD")
      unless opening
        stage_source(0, [])
        @item.import_latest_coinbase_data(admitted_roster: ROSTER)
      end
      purchase = activity("foreign-buy", "buy", Time.current - 1.minute).merge(
        "buy" => { "subtotal" => money("100", currency), "total" => money("102", currency), "fee" => money("2", currency) })
      provider = stage_source(opening ? 2 : 1, [ opening, purchase ].compact)
      provider.expects(:get_spot_price).with("SOL-EUR").returns(money("100").merge("base" => "SOL"))
    end

    def stage_source(sol_quantity, sol_rows)
      provider = mock("Coinbase wallet provider")
      @item.stubs(:coinbase_provider).returns(provider)
      wallets = ROSTER.values.reduce({}, :merge).map do |id, asset|
        quantity = id == @wallet.account_id ? sol_quantity : 0
        rows = id == @wallet.account_id ? sol_rows : []
        provider.expects(:get_transactions).with(id, limit: nil, budget: anything).returns(rows)
        { "id" => id, "name" => asset, "balance" => money(quantity.to_s, asset) }
      end
      provider.expects(:get_accounts).with(budget: anything).returns(wallets)
      provider
    end

    def sync
      CoinbaseItem::Syncer.new(@item).perform_sync(Struct.new(:window_start_date, :window_end_date).new)
    end

    def activity(id, type, at, qty: "1")
      { "id" => id, "type" => type, "status" => "completed", "created_at" => at.iso8601, "amount" => money(qty, "SOL") }
    end

    def money(amount, currency = "EUR") = { "amount" => amount, "currency" => currency }

    def fx_range(from, to, base: "USD", quote: "EUR")
      stub_request(:get, "https://api.frankfurter.dev/v2/rates?base=#{base}&quotes=#{quote}&from=#{from}&to=#{to}")
    end

    def quote(date, base: "USD", quote: "EUR", rate: 0.7)
      { date: date.iso8601, base: base, quote: quote, rate: rate }
    end

    def published_state
      [ @item.reload.attributes, @item.coinbase_accounts.order(:id).map(&:attributes), ExchangeRate.order(:id).map(&:attributes),
        @links.values.map do |account|
          [ account.reload.attributes, account.holdings.order(:id).map(&:attributes), account.balances.order(:id).map(&:attributes),
            account.entries.order(:id).includes(:entryable).map { |entry| [ entry.attributes, entry.entryable.attributes ] } ]
        end ]
    end
end
