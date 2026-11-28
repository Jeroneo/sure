require "test_helper"

class TradeRepublicItemsControllerTest < ActionDispatch::IntegrationTest
  include ProviderTestHelper

  setup do
    sign_in users(:family_admin)
  end

  # Redirecting back to Bank sync would collapse the open connection row. Only
  # this card is replaced, so the other cards keep their state.
  test "sync from the panel re-renders its card in place" do
    item = trade_republic_items(:configured_item)

    post sync_trade_republic_item_url(item, source: "panel"), as: :turbo_stream

    assert_turbo_stream action: "replace", target: TradeRepublic::ConnectionCardComponent.dom_id_for(item)
    assert_includes response.body, I18n.t("settings.providers.sync_provider_in_progress")
    assert item.reload.syncing?
  end

  # The Accounts page's Sync button posts here too, without the panel's source.
  test "sync from the Accounts page goes back to it" do
    post sync_trade_republic_item_url(trade_republic_items(:configured_item)),
         headers: { "Accept" => "text/vnd.turbo-stream.html, text/html, application/xhtml+xml", "Referer" => accounts_url }

    assert_redirected_to accounts_url
  end

  test "create rejects a web login without a PIN before persisting the item" do
    assert_no_difference "TradeRepublicItem.count" do
      post trade_republic_items_url, params: {
        trade_republic_item: {
          phone_number: "+491701234567",
          pin: ""
        }
      }
    end

    assert_redirected_to settings_providers_path(anchor: "trade-republic")
    assert_equal I18n.t("trade_republic_items.initiate_login.pin_required"), flash[:alert]
  end

  test "create redisplays the entered phone number after a validation failure" do
    assert_no_difference "TradeRepublicItem.count" do
      post trade_republic_items_url, params: {
        trade_republic_item: {
          phone_number: "+491701234567",
          pin: ""
        }
      }, headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }
    end

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "trade-republic-providers-panel"
    assert_includes response.body, I18n.t("trade_republic_items.initiate_login.pin_required")
    assert_select "input[name='trade_republic_item[phone_number]'][value='+491701234567']"
  end

  test "create adds a second connection without touching the first" do
    existing_item = trade_republic_items(:configured_item)
    pending = qr_challenge("new-item-challenge", "new-item-cookies")
    provider = mock
    provider.expects(:initiate_qr_login).returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "qr_pending", "pending_login_b64" => pending, "qr_code_payload" => "https://example.test/qr" }
      )
    )
    provider.stubs(:login_stage).returns("qr_pending")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_difference "TradeRepublicItem.count", 1 do
      post trade_republic_items_url, params: {
        login_method: "qr",
        trade_republic_item: { currency: "EUR" }
      }, headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }
    end

    assert_response :success
    new_item = families(:dylan_family).trade_republic_items.order(:created_at).last
    assert_equal pending, new_item.pending_login_state
    assert_select "[data-trade-republic-qr-challenge-ref-value=?] .qrcode svg", new_item.qr_challenge_ref
    assert_match(/\A[0-9a-f]{64}\z/, new_item.qr_challenge_ref)
    assert_not_includes response.body, pending
    assert_includes response.body, existing_item.name
    assert_includes response.body, new_item.name
    assert_equal existing_item.session_blob, existing_item.reload.session_blob
  end

  test "a connection whose session ended is not synced" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)

    assert_no_difference "Sync.count" do
      post sync_trade_republic_item_url(item), headers: { "Referer" => accounts_url }
    end

    assert_redirected_to accounts_url
  end

  test "sync from the panel says nothing started for a connection whose session ended" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)

    post sync_trade_republic_item_url(item, source: "panel"), as: :turbo_stream

    assert_turbo_stream action: "replace", target: TradeRepublic::ConnectionCardComponent.dom_id_for(item)
    assert_not_includes response.body, I18n.t("settings.providers.sync_provider_in_progress")
    assert_select "form[action='#{sync_trade_republic_item_path(item, source: "panel")}'] button[disabled]"
  end

  test "expired broker sync returns reconnect guidance instead of JSON success" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)
    assert_no_difference "Sync.count" do
      post sync_trade_republic_item_url(item, locale: :fr), as: :json
    end
    assert_response :unprocessable_entity
    assert_equal I18n.t("trade_republic_items.sync.errors.reauthentication_required", locale: :fr), response.parsed_body.fetch("error")
  end

  test "repair cannot queue a refresh for a cash-only connection" do
    item = trade_republic_items(:configured_item)
    cash = item.family.accounts.create!(name: "TR Cash", balance: 50, currency: "EUR", accountable: Depository.new)
    trade_republic_accounts(:cash_account).ensure_account_provider!(cash)
    TradeRepublicRepairJob.expects(:perform_later).never

    assert_no_difference "Sync.count" do
      post repair_trade_republic_item_url(item), headers: { "Referer" => accounts_url }
    end
    assert_redirected_to accounts_url
    assert_equal I18n.t("trade_republic_items.repair.unavailable"), flash[:alert]
    assert_nil flash[:notice]
  end

  test "Trade Republic PIN is filtered from logs" do
    parameter_filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    filtered_params = parameter_filter.filter(
      trade_republic_item: {
        pin: "1234",
        shipping: "express"
      }
    )

    assert_equal "[FILTERED]", filtered_params.dig(:trade_republic_item, :pin)
    assert_equal "express", filtered_params.dig(:trade_republic_item, :shipping)
  end

  test "update rejects a changed phone number without a PIN" do
    item = trade_republic_items(:configured_item)
    original_phone_number = item.phone_number
    original_session_blob = item.session_blob

    patch trade_republic_item_url(item), params: {
      trade_republic_item: {
        phone_number: "+491709999999",
        pin: ""
      }
    }

    assert_redirected_to settings_providers_path(anchor: "trade-republic")
    assert_equal I18n.t("trade_republic_items.update.pin_required"), flash[:alert]
    item.reload
    assert_equal original_phone_number, item.phone_number
    assert_equal original_session_blob, item.session_blob
  end

  test "update keeps the phone number when it is left blank" do
    item = trade_republic_items(:requires_update_item)
    provider = mock
    provider.expects(:initiate_login).returns(
      Provider::TradeRepublicClient::Result.new(data: { "status" => "verification_required", "pending_login_b64" => "pending" })
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    patch trade_republic_item_url(item), params: { trade_republic_item: { phone_number: "", pin: "1234" } }

    assert_equal "+491709876543", item.reload.phone_number
  end

  test "initiate login does not destroy a working session when the PIN is missing" do
    item = trade_republic_items(:configured_item)
    original_session_blob = item.session_blob

    post initiate_login_trade_republic_item_url(item)

    assert_redirected_to settings_providers_path(anchor: "trade-republic")
    assert_equal I18n.t("trade_republic_items.initiate_login.pin_required"), flash[:alert]
    item.reload
    assert_equal original_session_blob, item.session_blob
    assert_predicate item, :good?
  end

  test "standalone initiate login passes only the submitted PIN to the provider" do
    item = trade_republic_items(:configured_item)
    old_session = item.session_blob
    provider = mock
    provider.expects(:initiate_login).returns(Provider::TradeRepublicClient::Result.new(
      data: { "method" => "push", "pending_login_b64" => "new-push-challenge" }
    ))
    TradeRepublicItem.any_instance.expects(:trade_republic_provider).with(pin: "8246").returns(provider)

    post initiate_login_trade_republic_item_url(item), params: { trade_republic_item: { pin: "8246" } }, as: :json

    assert_response :ok
    assert_equal "new-push-challenge", item.reload.pending_login_state
    assert_equal old_session, item.session_blob
    assert_nil item.pin
    assert_not_includes response.body, "8246"
  end

  test "QR cancel is bound to the received challenge across polls and replacement" do
    item = trade_republic_items(:configured_item)
    old_session = item.session_blob
    challenge_a = qr_challenge("challenge-A", "initial-cookies-A")
    rotated_a = qr_challenge("challenge-A", "rotated-cookies-A")
    challenge_b = qr_challenge("challenge-B", "initial-cookies-B")
    provider = mock
    provider.expects(:initiate_qr_login).returns(qr_pending_result(challenge_a), qr_pending_result(challenge_b)).twice
    provider.expects(:poll_qr_login).with(pending_login_b64: challenge_a).returns(qr_pending_result(rotated_a))
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post initiate_qr_login_trade_republic_item_url(item), as: :json
    assert_response :accepted
    ref_a = response.parsed_body["challenge_ref"]
    post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: ref_a }, as: :json
    assert_response :ok
    assert_equal rotated_a, item.reload.pending_login_state

    post initiate_qr_login_trade_republic_item_url(item), as: :json
    assert_response :accepted
    ref_b = response.parsed_body["challenge_ref"]
    before = item.reload.attributes

    post cancel_qr_login_trade_republic_item_url(item), params: { challenge_ref: ref_a }, as: :json
    assert_response :conflict
    assert_equal before, item.reload.attributes
    post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: ref_a }, as: :json
    assert_response :conflict
    assert_equal before, item.reload.attributes
    post cancel_qr_login_trade_republic_item_url(item), as: :json
    assert_response :conflict
    assert_equal before, item.reload.attributes

    assert_match(/\A[0-9a-f]{64}\z/, ref_a)
    assert_match(/\A[0-9a-f]{64}\z/, ref_b)
    assert_not_equal ref_a, ref_b
    post cancel_qr_login_trade_republic_item_url(item), params: { challenge_ref: ref_b }, as: :json
    assert_response :ok
    assert_nil item.reload.pending_login_state
    assert_equal old_session, item.session_blob
  end

  test "QR poll requires the current challenge reference before calling the provider" do
    item = trade_republic_items(:configured_item)
    first = qr_challenge("old-challenge", "old-cookies")
    replacement = qr_challenge("replacement-challenge", "initial-cookies")
    rotated = qr_challenge("replacement-challenge", "rotated-cookies")
    item.update!(pending_login_state: first)
    old_ref = item.qr_challenge_ref
    item.update!(pending_login_state: replacement)
    current_ref = item.qr_challenge_ref
    before = item.reload.attributes
    calls = []
    result = qr_pending_result(rotated)
    provider = Object.new
    provider.define_singleton_method(:poll_qr_login) do |pending_login_b64:|
      calls << pending_login_b64
      result
    end
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    [ { challenge_ref: old_ref }, {} ].each do |params|
      post poll_qr_login_trade_republic_item_url(item), params: params, as: :json

      assert_response :conflict
      assert_equal false, response.parsed_body.fetch("retryable")
      assert_empty calls
      assert_equal before, item.reload.attributes
    end

    post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: current_ref }, as: :json

    assert_response :success
    assert_equal [ replacement ], calls
    assert_equal rotated, item.reload.pending_login_state
    assert_equal current_ref, item.qr_challenge_ref
  end

  test "QR cancel accepts the reference rendered in Settings after poll state rotates" do
    item = trade_republic_items(:configured_item)
    initial = qr_challenge("challenge-A", "initial-cookies-A")
    rotated = qr_challenge("challenge-A", "rotated-cookies-A")
    item.update!(pending_login_state: initial)

    get settings_providers_url
    assert_response :ok
    node = css_select("##{TradeRepublic::ConnectionCardComponent.dom_id_for(item)} [data-controller='trade-republic-qr']").sole
    ref = node["data-trade-republic-qr-challenge-ref-value"]
    assert_not_includes response.body, "challenge-A"
    assert_not_includes response.body, initial
    item.update!(pending_login_state: rotated)

    post cancel_qr_login_trade_republic_item_url(item), params: { challenge_ref: ref }, as: :turbo_stream
    assert_turbo_stream action: "replace", target: TradeRepublic::ConnectionCardComponent.dom_id_for(item)
    assert_nil item.reload.pending_login_state
    assert_match(/\A[0-9a-f]{64}\z/, ref)
  end

  test "initiate login clears an expired pending state when the PIN is missing" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: "expired-state")

    post initiate_login_trade_republic_item_url(item)

    assert_redirected_to settings_providers_path(anchor: "trade-republic")
    assert_equal I18n.t("trade_republic_items.initiate_login.pin_required"), flash[:alert]
    item.reload
    assert_nil item.pending_login_state
    assert_predicate item, :requires_update?
  end

  test "complete account setup creates and links the selected account" do
    item = trade_republic_items(:configured_item)
    provider_account = trade_republic_accounts(:main_account)

    assert_difference "Account.count", 1 do
      assert_difference "AccountProvider.count", 1 do
        post complete_account_setup_trade_republic_item_url(item), params: {
          account_ids: [ provider_account.id ]
        }
      end
    end

    assert_redirected_to accounts_path
    provider_account.reload
    assert_not_nil provider_account.current_account
  end

  test "expired setup uses local valuation without booking stored broker activity" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)
    provider = trade_republic_accounts(:main_account)
    TradeRepublicAccount::Processor.expects(:new).never
    TradeRepublicAccount::BalanceMaterializer.any_instance.expects(:materialize_balances).once

    assert_no_difference [ "Sync.count", "Trade.count", "Transaction.count", "Transfer.count" ] do
      post complete_account_setup_trade_republic_item_url(item), params: { account_ids: [ provider.id ] }
    end
    assert_redirected_to accounts_path
    assert_not_nil provider.reload.current_account
    assert_equal I18n.t("trade_republic_items.sync.errors.reauthentication_required"), flash[:alert]
  end

  test "expired linking failure without published positions retains the link and does not promise retry" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)
    provider = trade_republic_accounts(:main_account)
    account = item.family.accounts.create!(name: "Manual brokerage", balance: 50, currency: "EUR", accountable: Investment.new)
    TradeRepublicAccount::Processor.expects(:new).never
    TradeRepublicAccount::BalanceMaterializer.any_instance.expects(:materialize_balances).raises("valuation failed")

    assert_no_difference [ "Sync.count", "Entry.count", "Valuation.count" ] do
      post link_existing_account_trade_republic_items_url, params: { account_id: account.id, trade_republic_account_id: provider.id }
    end
    assert_redirected_to account_path(account)
    assert_equal account, provider.reload.current_account
    assert_equal 50, account.reload.balance
    assert_includes flash[:alert], I18n.t("trade_republic_items.setup_feedback.valuation_failed")
    assert_includes flash[:alert], I18n.t("trade_republic_items.sync.errors.reauthentication_required")
    assert_not_includes flash[:alert], I18n.t("trade_republic_items.setup_feedback.local_retry_queued")
  end

  test "expired linking with published positions coalesces an eligible local retry" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)
    provider = trade_republic_accounts(:main_account)
    provider.update!(position_snapshot: { "version" => 1, "positions" => {}, "complete_observed_at" => 1.day.ago.iso8601 })
    account = item.family.accounts.create!(name: "Manual brokerage", balance: 0, currency: "EUR", accountable: Investment.new)
    pending_sync = account.sync_later
    TradeRepublicAccount::Processor.expects(:new).never
    TradeRepublicAccount::BalanceMaterializer.any_instance.expects(:materialize_balances).raises("valuation failed")

    assert_no_difference "Sync.count" do
      post link_existing_account_trade_republic_items_url, params: { account_id: account.id, trade_republic_account_id: provider.id }
    end
    assert_equal account, provider.reload.current_account
    assert_equal [ pending_sync.id ], account.syncs.ids
    assert_empty item.syncs
    assert_includes flash[:alert], I18n.t("trade_republic_items.setup_feedback.local_retry_queued")
  end

  [ [ :setup, "TRSETUP.DE", "XETR", "yahoo_finance", "DE0000001202", true ],
    [ :link, "SOLEUR", "BNCX", "binance_public", "XF000SOL0009", false ] ].each do |route, ticker, mic, market_provider, isin, market_available|
    test "expired #{route} runs #{market_provider} and fallback FX before publishing, even with a dated fallback" do
      item = trade_republic_items(:configured_item)
      item.update_columns(session_expires_at: 1.minute.ago)
      TradeRepublicItem.any_instance.expects(:trade_republic_provider).never
      provider = trade_republic_accounts(:main_account)
      wallet = item.family.accounts.create!(name: "Manual brokerage", balance: 50, currency: "EUR", accountable: Investment.new) if route == :link
      security = Security.create!(ticker: ticker, name: ticker, exchange_operating_mic: mic, price_provider: market_provider,
        logo_url: "https://example.test/fixture.svg")
      at = 1.day.ago.change(hour: 12)
      provider.update!(last_positions_sync: at, holdings_snapshot_complete: true, raw_timeline_payload: [], raw_positions_payload: [
        { "isin" => isin, "symbol" => ticker, "exchange_slug" => mic, "quantity" => "2", "price" => "20",
          "price_currency" => "CHF", "price_source" => "ticker", "price_observed_at" => at.iso8601 }
      ])
      item.family.update!(currency: "EUR")
      ExchangeRate.where(from_currency: "CHF", to_currency: "EUR").delete_all
      # One cache-only rate makes the fallback immediately usable on setup.
      ExchangeRate.create!(date: at.to_date, from_currency: "CHF", to_currency: "EUR", rate: 0.8) if market_available
      Setting.stubs(:enabled_securities_providers).returns([ market_provider ])
      market = mock(market_provider)
      Provider::Registry.any_instance.stubs(:get_provider).with(market_provider.to_sym).returns(market)
      depth = Account.connection.open_transactions
      market.expects(:fetch_security_prices).with do |**kwargs|
        assert_equal depth, Account.connection.open_transactions, "price fetch ran under a financial transaction"
        assert_empty provider.reload.current_account.holdings
        kwargs[:symbol] == ticker && kwargs[:end_date] == Date.current
      end.returns(provider_success_response(market_available ? [ Provider::SecurityConcept::Price.new(symbol: ticker,
        exchange_operating_mic: mic, date: Date.current, currency: "EUR", price: 27) ] : []))
      unless market_available
        fx = mock("CHF/EUR provider")
        ExchangeRate.stubs(:provider).returns(fx)
        fx.expects(:fetch_exchange_rates).with do |**kwargs|
          assert_equal depth, Account.connection.open_transactions, "FX fetch ran under a financial transaction"
          assert_empty provider.reload.current_account.holdings
          kwargs[:from] == "CHF" && kwargs[:to] == "EUR" && kwargs[:end_date] == at.to_date
        end.returns(provider_success_response([ Provider::ExchangeRateConcept::Rate.new(date: at.to_date,
          from: "CHF", to: "EUR", rate: BigDecimal("0.8")) ]))
      end

      assert_no_difference [ "Sync.count", "Trade.count", "Transaction.count", "Transfer.count" ] do
        if route == :setup
          post complete_account_setup_trade_republic_item_url(item), params: { account_ids: [ provider.id ] }
        else
          post link_existing_account_trade_republic_items_url, params: { account_id: wallet.id, trade_republic_account_id: provider.id }
        end
      end

      account = provider.reload.current_account
      assert_redirected_to(route == :setup ? accounts_path : account_path(wallet))
      assert_equal I18n.t("trade_republic_items.sync.errors.reauthentication_required"), flash[:alert]
      assert_equal(market_available ? 54 : 32, account.balance)
      assert_equal [ security.id, 2 ], account.current_holdings.sole.attributes.values_at("security_id", "qty")
      assert_equal(market_available ? "market" : "ticker", provider.position_snapshot.dig("published_positions", security.id, "price_source"))
    end
  end

  test "ready setup queues the broker only even for duplicate selections" do
    item = trade_republic_items(:configured_item)
    provider_account = trade_republic_accounts(:main_account)
    TradeRepublicAccount::Processor.expects(:new).never
    TradeRepublicAccount::BalanceMaterializer.any_instance.expects(:materialize_balances).once

    assert_difference "Sync.count", 1 do
      post complete_account_setup_trade_republic_item_url(item), params: { account_ids: [ provider_account.id, provider_account.id ] }
    end

    assert_equal 1, item.syncs.count
    assert_equal 0, provider_account.reload.current_account.syncs.count
  end

  test "expired cash setup does not schedule local investment valuation" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)
    cash = item.trade_republic_accounts.find_by!(kind: "cash")

    assert_no_difference "Sync.count" do
      post complete_account_setup_trade_republic_item_url(item), params: { account_ids: [ cash.id ] }
    end
    assert_not_nil cash.reload.current_account
  end

  test "Accounts and Providers explain normal expiry and conditional repricing in English and French" do
    trade_republic_items(:requires_update_item)
    {
      en: [ "about 24 hours", "import new activity and updated quantities", "when market quotes are available" ],
      fr: [ "environ 24 heures", "importer les nouvelles opérations et les quantités actualisées", "si des cours de marché sont disponibles" ]
    }.each do |locale, clauses|
      [ accounts_url(locale: locale), settings_providers_url(locale: locale) ].each do |url|
        get url
        assert_response :success
        clauses.each { |clause| assert_includes response.body, clause }
      end
    end
  end

  test "opening account setup after the session ended starts no sync" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)
    item.trade_republic_accounts.destroy_all

    assert_no_difference "Sync.count" do
      get setup_accounts_trade_republic_item_url(item)
    end
  end

  test "complete account setup creates a Crypto exchange account for the Crypto account" do
    item = trade_republic_items(:configured_item)
    provider_account = item.trade_republic_accounts.create!(
      name: "Trade Republic Crypto", kind: "crypto", trade_republic_account_id: "crypto:DE1", currency: "EUR"
    )

    post complete_account_setup_trade_republic_item_url(item), params: { account_ids: [ provider_account.id ] }

    account = provider_account.reload.current_account
    assert_equal "Crypto", account.accountable_type
    assert_equal "exchange", account.accountable.subtype
  end

  test "complete account setup rolls back an account when linking fails" do
    item = trade_republic_items(:configured_item)
    provider_account = trade_republic_accounts(:main_account)
    TradeRepublicAccount.any_instance.stubs(:ensure_account_provider!).returns(nil)

    assert_no_difference "Account.count" do
      assert_no_difference "AccountProvider.count" do
        post complete_account_setup_trade_republic_item_url(item), params: {
          account_ids: [ provider_account.id ]
        }
      end
    end

    assert_redirected_to setup_accounts_trade_republic_item_path(item)
    assert_equal I18n.t("trade_republic_items.complete_account_setup.partial_failure", count: 1), flash[:alert]
  end

  test "link_existing_account rejects an account already connected to another provider" do
    item = trade_republic_items(:no_session_item)
    trade_republic_account = trade_republic_accounts(:pending_setup_account)
    account = accounts(:connected)
    account.reload
    assert_not_nil account.plaid_account_id

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_trade_republic_items_url, params: {
        account_id: account.id,
        trade_republic_account_id: trade_republic_account.id
      }
    end

    assert_redirected_to account_path(account)
    assert_equal I18n.t("trade_republic_items.link_existing_account.only_manual_investment"), flash[:alert]
    trade_republic_account.reload
    assert_nil trade_republic_account.current_account
    assert_equal item, trade_republic_account.trade_republic_item
  end

  test "link_existing_account links the Crypto account only to a Crypto exchange account" do
    item = trade_republic_items(:configured_item)
    crypto_provider = item.trade_republic_accounts.create!(
      name: "Trade Republic Crypto", kind: "crypto", trade_republic_account_id: "crypto:DE1", currency: "EUR"
    )
    family = item.family
    wallet = family.accounts.create!(name: "Wallet", balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "wallet"))
    exchange = family.accounts.create!(name: "Exchange", balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "exchange"))
    TradeRepublicAccount::Processor.expects(:new).never
    TradeRepublicAccount::BalanceMaterializer.any_instance.expects(:materialize_balances).once

    post link_existing_account_trade_republic_items_url, params: { account_id: wallet.id, trade_republic_account_id: crypto_provider.id }
    assert_nil crypto_provider.reload.current_account

    post link_existing_account_trade_republic_items_url, params: { account_id: exchange.id, trade_republic_account_id: crypto_provider.id }
    assert_equal exchange, crypto_provider.reload.current_account
  end

  test "mixed portfolio blocks both kinds of new Crypto linkage without touching either account" do
    item = trade_republic_items(:configured_item)
    portfolio = trade_republic_accounts(:main_account)
    mixed = item.family.accounts.create!(name: "Mixed portfolio", balance: 75, currency: "EUR",
      accountable: Investment.new, plaid_account: plaid_accounts(:one))
    portfolio.ensure_account_provider!(mixed)
    crypto = item.trade_republic_accounts.create!(name: "Crypto", kind: "crypto", trade_republic_account_id: "crypto:DE1234", currency: "EUR")
    existing = item.family.accounts.create!(name: "Manual Crypto", balance: 10, currency: "EUR", accountable: Crypto.new(subtype: "exchange"))
    before = [ mixed.reload.attributes, existing.reload.attributes ]
    TradeRepublicAccount::Processor.expects(:new).never
    TradeRepublicAccount::BalanceMaterializer.expects(:new).never

    assert_no_difference [ "Account.count", "AccountProvider.count", "Sync.count", "Entry.count" ] do
      post complete_account_setup_trade_republic_item_url(item), params: { account_ids: [ crypto.id ] }
      assert_redirected_to setup_accounts_trade_republic_item_path(item)
      assert_equal I18n.t("trade_republic_items.setup_feedback.crypto_split_blocked"), flash[:alert]
      post link_existing_account_trade_republic_items_url, params: { account_id: existing.id, trade_republic_account_id: crypto.id }
      assert_redirected_to account_path(existing)
      assert_equal I18n.t("trade_republic_items.setup_feedback.crypto_split_blocked"), flash[:alert]
    end
    assert_nil crypto.reload.current_account
    assert_equal mixed, portfolio.reload.current_account
    assert_equal before, [ mixed.reload.attributes, existing.reload.attributes ]
  end

  test "account setup offers only matching manual accounts for linking" do
    item = trade_republic_items(:configured_item)
    item.trade_republic_accounts.create!(
      name: "Trade Republic Crypto", kind: "crypto", trade_republic_account_id: "crypto:DE1", currency: "EUR"
    )
    item.family.accounts.create!(name: "Cold Wallet", balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "wallet"))
    item.family.accounts.create!(name: "Crypto Exchange", balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "exchange"))

    get setup_accounts_trade_republic_item_url(item)

    assert_response :success
    options = css_select("select[name='account_id'] option").map(&:text)
    assert options.any? { |option| option.start_with?("Crypto Exchange") }
    assert_not options.any? { |option| option.start_with?("Cold Wallet") }
  end

  test "link_existing_account does not link the portfolio to a Crypto account" do
    item = trade_republic_items(:configured_item)
    portfolio = trade_republic_accounts(:main_account)
    exchange = item.family.accounts.create!(name: "Exchange", balance: 0, currency: "EUR", accountable: Crypto.new(subtype: "exchange"))

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_trade_republic_items_url, params: { account_id: exchange.id, trade_republic_account_id: portfolio.id }
    end
    assert_equal I18n.t("trade_republic_items.link_existing_account.only_manual_investment"), flash[:alert]
  end

  test "successful QR polling can complete without a phone number" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    pending = qr_challenge("qr-challenge", "qr-cookies")
    item.update!(pending_login_state: pending)
    provider = mock
    provider.expects(:poll_qr_login).with(pending_login_b64: pending).returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "qr-session", "account" => { "brokerage_account_id" => "DE-NEW-QR" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)
    TradeRepublicItem.any_instance.stubs(:syncing?).returns(true)

    post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: item.qr_challenge_ref }, as: :json

    assert_response :success
    item.reload
    assert_predicate item, :good?
    assert_predicate item, :session_configured?
    assert_nil item.pending_login_state
    assert_nil item.phone_number
  end

  test "QR polling exposes transient provider failures as retryable" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    pending = qr_challenge("qr-challenge", "qr-cookies")
    item.update!(pending_login_state: pending)
    provider = mock
    provider.expects(:poll_qr_login).with(pending_login_b64: pending).raises(
      Provider::TradeRepublicClient::Timeout,
      "Trade Republic WebSocket timed out"
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: item.qr_challenge_ref }, as: :json

    assert_response :service_unavailable
    assert_equal true, JSON.parse(response.body).fetch("retryable")
    assert_equal pending, item.reload.pending_login_state
  end

  test "QR polling persists pending state from retryable provider failure" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    pending = qr_challenge("qr-challenge", "qr-cookies")
    item.update!(pending_login_state: pending)
    provider = mock
    error = Provider::TradeRepublicClient::TransientProviderError.new("Trade Republic login failed")
    progressed = qr_challenge("qr-challenge", "qr-cookies-with-process")
    error.define_singleton_method(:pending_login_b64) { progressed }
    provider.expects(:poll_qr_login).with(pending_login_b64: pending).raises(error)
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: item.qr_challenge_ref }, as: :json

    assert_response :service_unavailable
    assert_equal true, JSON.parse(response.body).fetch("retryable")
    assert_equal progressed, item.reload.pending_login_state
  end

  test "QR polling records retryable provider failures for support" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    pending = qr_challenge("qr-challenge", "qr-cookies")
    item.update!(pending_login_state: pending)
    provider = mock
    provider.expects(:poll_qr_login).raises(Provider::TradeRepublicClient::RateLimited, "Slow down")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_difference -> { DebugLogEntry.where(source: "trade_republic", level: "info").count }, 1 do
      post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: item.qr_challenge_ref }, as: :json
    end

    assert_response :too_many_requests
    entry = DebugLogEntry.where(source: "trade_republic").order(:created_at).last
    assert_equal families(:dylan_family), entry.family
    assert_includes entry.message, "RateLimited"
  end

  test "QR polling does not log provider response content from malformed responses" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    pending = qr_challenge("qr-challenge", "qr-cookies")
    item.update!(pending_login_state: pending)
    provider = mock
    provider.expects(:poll_qr_login).raises(
      Provider::TradeRepublicClient::MalformedResponse,
      "Trade Republic returned invalid JSON: unexpected token at '<html>secret-body</html>'"
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_difference -> { DebugLogEntry.where(source: "trade_republic", level: "warn").count }, 1 do
      post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: item.qr_challenge_ref }, as: :json
    end

    entry = DebugLogEntry.where(source: "trade_republic").order(:created_at).last
    assert_includes entry.message, "MalformedResponse"
    assert_not_includes entry.message, "secret-body"
  end

  test "QR polling does not restore a login cancelled while a retryable poll was in flight" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    pending = qr_challenge("qr-challenge", "qr-cookies")
    item.update!(pending_login_state: pending)
    error = Provider::TradeRepublicClient::TransientProviderError.new("Trade Republic login failed")
    progressed = qr_challenge("qr-challenge", "qr-cookies-with-process")
    error.define_singleton_method(:pending_login_b64) { progressed }
    provider = Object.new
    provider.define_singleton_method(:poll_qr_login) do |pending_login_b64:|
      TradeRepublicItem.find(item.id).update!(pending_login_state: nil)
      raise error
    end
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: item.qr_challenge_ref }, as: :json

    assert_response :service_unavailable
    assert_nil item.reload.pending_login_state
  end

  test "expired QR poll does not clear a newer QR login" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    pending = qr_challenge("qr-challenge", "qr-cookies")
    item.update!(pending_login_state: pending)
    provider = Object.new
    replacement = qr_challenge("new-qr-challenge", "new-qr-cookies")
    provider.define_singleton_method(:poll_qr_login) do |pending_login_b64:|
      TradeRepublicItem.find(item.id).update!(pending_login_state: replacement)
      raise Provider::TradeRepublicClient::LoginExpired, "Trade Republic login expired"
    end
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: item.qr_challenge_ref }, as: :json

    assert_response :conflict
    assert_equal replacement, item.reload.pending_login_state
  end

  test "QR polling does not connect a login cancelled while the poll was in flight" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :requires_update
    )
    pending = qr_challenge("qr-challenge", "qr-cookies")
    item.update!(pending_login_state: pending)
    provider = Object.new
    provider.define_singleton_method(:poll_qr_login) do |pending_login_b64:|
      TradeRepublicItem.find(item.id).update!(pending_login_state: nil)
      Provider::TradeRepublicClient::Result.new(data: { "status" => "confirmed", "session_txt" => "qr-session" })
    end
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: item.qr_challenge_ref }, as: :json

    assert_response :conflict
    assert_equal false, JSON.parse(response.body).fetch("retryable")
    item.reload
    assert_predicate item, :requires_update?
    assert_not item.session_configured?
    assert_nil item.pending_login_state
  end

  test "successful web login renders a dialog button that closes the modal" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: web_challenge("pending-login"))
    provider = mock
    provider.expects(:complete_login).with(pending_login_b64: web_challenge("pending-login")).returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "session", "account" => { "brokerage_account_id" => "DE-NEW-WEB" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)
    TradeRepublicItem.any_instance.stubs(:syncing?).returns(true)

    post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_includes response.body, 'data-action="DS--dialog#close"'
    assert_includes response.body, I18n.t("settings.providers.trade_republic_panel.connection_success.close")
  end

  test "pending push login poll stores the new state without re-rendering the card" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: web_challenge("pending-login"))
    progressed = web_challenge("pending-login", progress: "pending-login-2")
    provider = mock
    provider.expects(:complete_login).with(pending_login_b64: web_challenge("pending-login")).returns(
      Provider::TradeRepublicClient::Result.new(data: { "status" => "pending", "pending_login_b64" => progressed })
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: login_poller_headers

    assert_response :no_content
    assert_empty response.body
    assert_equal progressed, item.reload.pending_login_state
  end

  test "manual push login status check re-renders only that connection's card while pending" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: web_challenge("pending-login"))
    provider = mock
    provider.expects(:complete_login).returns(
      Provider::TradeRepublicClient::Result.new(data: { "status" => "pending" })
    )
    provider.stubs(:login_stage).returns("waiting_for_approval")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    card_id = TradeRepublic::ConnectionCardComponent.dom_id_for(item)
    assert_includes response.body, %(target="#{card_id}")
    assert_not_includes response.body, %(target="trade-republic-providers-panel")
    assert_equal web_challenge("pending-login"), item.reload.pending_login_state
  end

  test "manual push login status check shows a rate limit on the card" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: web_challenge("pending-login"))
    provider = mock
    provider.expects(:complete_login).raises(Provider::TradeRepublicClient::RateLimited, "slow down")
    provider.stubs(:login_stage).returns("waiting_for_approval")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_includes response.body, "slow down"
    assert_equal web_challenge("pending-login"), item.reload.pending_login_state
  end

  test "expired push login replaces only that connection's card" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: web_challenge("pending-login"))
    provider = mock
    provider.expects(:complete_login).raises(Provider::TradeRepublicClient::LoginExpired, "expired")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    card_id = TradeRepublic::ConnectionCardComponent.dom_id_for(item)
    assert_includes response.body, %(target="#{card_id}")
    assert_not_includes response.body, %(target="trade-republic-providers-panel")
    assert_not_includes response.body, trade_republic_items(:configured_item).name
    assert_nil item.reload.pending_login_state
  end

  test "retryable push login poll failures keep the login pending for the poller's backoff" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: web_challenge("pending-login"))
    provider = mock
    provider.expects(:complete_login).twice
      .raises(Provider::TradeRepublicClient::RateLimited, "slow down")
      .then.raises(Provider::TradeRepublicClient::TransientProviderError, "unavailable")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_difference -> { DebugLogEntry.where(source: "trade_republic", level: "info").count }, 2 do
      post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: login_poller_headers
      assert_response :too_many_requests

      post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: login_poller_headers
      assert_response :service_unavailable
    end

    assert_empty response.body
    assert_equal web_challenge("pending-login"), item.reload.pending_login_state
  end

  test "fatal push login poll failure stops polling and shows the error" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: web_challenge("pending-login"))
    provider = mock
    provider.expects(:complete_login).raises(Provider::TradeRepublicClient::InvalidChallenge, "Login state is invalid")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_difference -> { DebugLogEntry.where(source: "trade_republic", level: "warn").count }, 1 do
      post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }
    end

    assert_response :success
    assert_includes response.body, "Login state is invalid"
    assert_not_includes response.body, 'data-controller="trade-republic-login"'
    assert_nil item.reload.pending_login_state
  end

  test "fatal push login poll failure keeps a newer login started meanwhile" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: web_challenge("old-login"))
    provider = mock
    # A new login replaces the state while the old poll waits on the provider.
    provider.expects(:complete_login).with do |pending_login_b64:|
      TradeRepublicItem.where(id: item.id).update_all(pending_login_state: web_challenge("new-login"))
      pending_login_b64 == web_challenge("old-login")
    end.raises(Provider::TradeRepublicClient::InvalidChallenge, "Login state is invalid")
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: login_poller_headers

    assert_response :no_content
    assert_equal web_challenge("new-login"), item.reload.pending_login_state
  end

  test "completed push login from an old poll keeps a newer login started meanwhile" do
    item = trade_republic_items(:requires_update_item)
    item.update!(pending_login_state: web_challenge("old-login"))
    provider = mock
    provider.expects(:complete_login).with do |pending_login_b64:|
      TradeRepublicItem.where(id: item.id).update_all(pending_login_state: web_challenge("new-login"))
      pending_login_b64 == web_challenge("old-login")
    end.returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "old-session", "account" => { "brokerage_account_id" => "DE9999" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: login_poller_headers

    assert_response :no_content
    item.reload
    assert_equal web_challenge("new-login"), item.pending_login_state
    assert_not_equal "old-session", item.session_blob
  end

  test "duplicate push login from an old poll keeps a newer login started meanwhile" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :requires_update, pending_login_state: web_challenge("old-login")
    )
    provider = mock
    provider.expects(:complete_login).with do |pending_login_b64:|
      TradeRepublicItem.where(id: item.id).update_all(pending_login_state: web_challenge("new-login"))
      pending_login_b64 == web_challenge("old-login")
    end.returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "duplicate-session", "account" => { "brokerage_account_id" => "DE1234" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: login_poller_headers

    assert_response :no_content
    item.reload
    assert_equal web_challenge("new-login"), item.pending_login_state
    assert_not_predicate item, :scheduled_for_deletion?
  end

  test "push login for an account already connected by another item is discarded" do
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :requires_update, pending_login_state: web_challenge("pending-login")
    )
    provider = mock
    provider.expects(:complete_login).with(pending_login_b64: web_challenge("pending-login")).returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "duplicate-session", "account" => { "brokerage_account_id" => "DE1234" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_includes response.body, %(target="trade-republic-providers-panel")
    assert_includes response.body, I18n.t("trade_republic_items.duplicate_connection")
    item.reload
    assert_predicate item, :scheduled_for_deletion?
    assert_not item.session_configured?
    assert_nil item.pending_login_state
  end

  test "QR login for an account already connected by another item is discarded" do
    pending = qr_challenge("qr-challenge", "qr-cookies")
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :requires_update, pending_login_state: pending
    )
    provider = mock
    provider.expects(:poll_qr_login).with(pending_login_b64: pending).returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "duplicate-session", "account" => { "brokerage_account_id" => "DE1234" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    assert_no_difference -> { item.syncs.count } do
      post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: item.qr_challenge_ref }, as: :json
    end

    assert_response :success
    assert_equal({ "status" => "duplicate_connection", "error" => I18n.t("trade_republic_items.duplicate_connection") }, response.parsed_body)
    assert_equal I18n.t("trade_republic_items.duplicate_connection"), flash[:alert]
    item.reload
    assert_predicate item, :scheduled_for_deletion?
    assert_not item.session_configured?
    assert_predicate trade_republic_items(:configured_item).reload, :session_configured?
  end

  test "a login for an account another item already claimed before its first sync is treated as a duplicate" do
    other_item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :good, session_blob: "not-yet-synced", brokerage_account_id: "DE9999"
    )
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :requires_update, pending_login_state: web_challenge("pending-login")
    )
    provider = mock
    provider.expects(:complete_login).with(pending_login_b64: web_challenge("pending-login")).returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "duplicate-session", "account" => { "brokerage_account_id" => "DE9999" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

    post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_includes response.body, I18n.t("trade_republic_items.duplicate_connection")
    item.reload
    assert_predicate item, :scheduled_for_deletion?
    assert_nil item.brokerage_account_id
    assert_equal "DE9999", other_item.reload.brokerage_account_id
  end

  test "a race lost against a concurrent login for the same account is handled as a duplicate, not a server error" do
    # A real row for the account the concurrent winner just claimed, so the
    # unique index -- not a stub -- is what rejects this item's write below.
    families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :good, session_blob: "winner", brokerage_account_id: "DE1234"
    )
    item = families(:dylan_family).trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :requires_update, pending_login_state: web_challenge("pending-login")
    )
    provider = mock
    provider.expects(:complete_login).with(pending_login_b64: web_challenge("pending-login")).returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "session", "account" => { "brokerage_account_id" => "DE1234" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)
    # Force the early check to miss it, as a genuinely concurrent request
    # would (the winner's row exists, but not yet at the moment this request
    # checked) -- only the unique index catches it from here.
    TradeRepublicItemsController.any_instance.stubs(:duplicate_connection?).returns(false)

    post poll_login_trade_republic_item_url(item, challenge_ref: item.login_challenge_ref(:approval)), headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }

    assert_response :success
    assert_includes response.body, I18n.t("trade_republic_items.duplicate_connection")
    item.reload
    assert_predicate item, :scheduled_for_deletion?
    assert_nil item.brokerage_account_id
  end

  test "reconnecting an item to its own account is not treated as a duplicate" do
    item = trade_republic_items(:configured_item)
    pending = qr_challenge("qr-challenge", "qr-cookies")
    item.update!(pending_login_state: pending, status: :requires_update)
    provider_account = trade_republic_accounts(:main_account)
    account = item.family.accounts.create!(name: "Linked portfolio", balance: 7, currency: "EUR", accountable: Investment.new)
    provider_account.ensure_account_provider!(account)
    provider = mock
    provider.expects(:poll_qr_login).with(pending_login_b64: pending).returns(
      Provider::TradeRepublicClient::Result.new(
        data: { "status" => "ok", "session_txt" => "fresh-session", "account" => { "brokerage_account_id" => "DE1234" } }
      )
    )
    TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)
    TradeRepublicItem.any_instance.stubs(:syncing?).returns(true)

    post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: item.qr_challenge_ref }, as: :json

    assert_response :success
    item.reload
    assert_predicate item, :good?
    assert_equal "fresh-session", item.session_blob
    assert_equal "DE1234", item.brokerage_account_id
    assert_equal account.id, provider_account.reload.account_provider.account_id
    assert_not item.scheduled_for_deletion?
  end

  [ [ :complete_login, :complete_login, false ], [ :poll_login, :complete_login, true ],
    [ :poll_qr_login, :poll_qr_login, true ] ].each do |action, provider_method, legacy|
    test "#{action} refuses an unrelated brokerage on a linked #{legacy ? 'legacy' : 'identified'} item" do
      item = trade_republic_items(:configured_item)
      pending = action == :poll_qr_login ? qr_challenge("qr-challenge", "qr-cookies") : web_challenge("challenge", code: action == :complete_login)
      item.update!(brokerage_account_id: legacy ? nil : "DE1234", pending_login_state: pending)
      provider_account = trade_republic_accounts(:main_account)
      account = item.family.accounts.create!(name: "Linked portfolio", balance: 7, currency: "EUR", accountable: Investment.new)
      provider_account.ensure_account_provider!(account)
      provider_account.update!(raw_timeline_payload: [ { "id" => "old-broker-event" } ])
      account.entries.create!(name: "Existing entry", date: Date.current, amount: 7, currency: "EUR", entryable: Transaction.new)
      before = [ item.attributes, provider_account.reload.attributes, provider_account.account_provider.attributes,
        account.reload.attributes, account.entries.order(:id).map(&:attributes) ]
      provider = stub(login_stage: nil, qr_login?: false, login_method: nil)
      provider.expects(provider_method).returns(Provider::TradeRepublicClient::Result.new(data: {
        "status" => "ok", "session_txt" => "unrelated-session", "account" => { "brokerage_account_id" => "DEUNRELATED" }
      }))
      TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

      assert_no_difference("Sync.count") do
        if action == :poll_qr_login
          post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: item.qr_challenge_ref }, as: :json
        else
          kind = action == :complete_login ? :code : :approval
          login_params = { trade_republic_login: { code: "123456" } } if kind == :code
          post public_send("#{action}_trade_republic_item_url", item, challenge_ref: item.login_challenge_ref(kind)), params: login_params, headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }
        end
      end

      assert_equal before, [ item.reload.attributes, provider_account.reload.attributes, provider_account.account_provider.attributes,
        account.reload.attributes, account.entries.order(:id).map(&:attributes) ]
      assert_response(action == :poll_qr_login ? :unprocessable_entity : :success)
      assert_includes response.body, "Reconnect the original account"
    end
  end

  [ [ :complete_login, :complete_login ], [ :poll_login, :complete_login ], [ :poll_qr_login, :poll_qr_login ] ].product([ "DE1234", "DEOTHER" ]).each do |(action, provider_method), brokerage|
    test "#{action} binds #{brokerage} against unlinked legacy history" do
      item = trade_republic_items(:configured_item)
      pending = action == :poll_qr_login ? qr_challenge("qr-challenge", "qr-cookies") : web_challenge("legacy-challenge", code: action == :complete_login)
      item.update!(brokerage_account_id: nil, pending_login_state: pending, newest_event_id: "old-event",
        timeline_cursors: { "timelineTransactions" => { "newest_event_id" => "old-event", "backfill_cursor" => "old-page" } })
      portfolio = trade_republic_accounts(:main_account)
      portfolio.update!(raw_timeline_payload: [ { "id" => "old-event", "timestamp" => "2026-11-01" } ])
      assert_nil portfolio.account_provider
      before = [ item.attributes, item.trade_republic_accounts.order(:id).map(&:attributes) ]
      provider = stub(login_stage: nil, qr_login?: false, login_method: nil)
      provider.expects(provider_method).returns(Provider::TradeRepublicClient::Result.new(data: {
        "status" => "ok", "session_txt" => "verified-session", "account" => { "brokerage_account_id" => brokerage }
      }))
      TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)
      TradeRepublicItem.any_instance.stubs(:syncing?).returns(true)

      assert_no_difference([ "Sync.count", "AccountProvider.count" ]) do
        if action == :poll_qr_login
          post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: item.qr_challenge_ref }, as: :json
        else
          kind = action == :complete_login ? :code : :approval
          login_params = { trade_republic_login: { code: "123456" } } if kind == :code
          post public_send("#{action}_trade_republic_item_url", item, challenge_ref: item.login_challenge_ref(kind)), params: login_params, headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }
        end
      end

      if brokerage == "DE1234"
        assert_response :success
        assert_equal brokerage, item.reload.brokerage_account_id
        assert_equal "verified-session", item.session_blob
        assert_nil item.pending_login_state
        assert_equal before.first.slice("newest_event_id", "timeline_cursors"), item.attributes.slice("newest_event_id", "timeline_cursors")
        assert_equal before.last, item.trade_republic_accounts.order(:id).map(&:attributes)
      else
        assert_equal before, [ item.reload.attributes, item.trade_republic_accounts.order(:id).map(&:attributes) ]
        assert_includes response.body, "Reconnect the original account"
      end
    end
  end

  [ [ :complete_login, :complete_login, :success ], [ :complete_login, :complete_login, :pending ],
    [ :complete_login, :complete_login, :expired ], [ :poll_login, :complete_login, :success ],
    [ :poll_qr_login, :poll_qr_login, :expired ], [ :poll_qr_login, :poll_qr_login, :retryable ] ].each do |action, provider_method, outcome|
    test "#{action} #{outcome} cannot write after the same challenge bytes were reused" do
      item = trade_republic_items(:configured_item)
      pending = action == :poll_qr_login ? qr_challenge("same-challenge", "qr-cookies") : web_challenge("same-challenge", code: action == :complete_login)
      item.update!(brokerage_account_id: "DE1234", pending_login_state: pending)
      before = nil
      provider = Object.new
      provider.define_singleton_method(:login_stage) { |**| nil }
      provider.define_singleton_method(:qr_login?) { |**| false }
      provider.define_singleton_method(:login_method) { |**| nil }
      provider.define_singleton_method(provider_method) do |pending_login_b64:, **|
        raise "unexpected challenge" unless pending_login_b64 == pending
        successor = TradeRepublicItem.find(item.id)
        successor.update!(pending_login_state: nil)
        successor.update!(pending_login_state: pending)
        before = successor.reload.attributes
        case outcome
        when :expired
          raise Provider::TradeRepublicClient::LoginExpired, "expired challenge"
        when :retryable
          error = Provider::TradeRepublicClient::Timeout.new("retry later")
          error.define_singleton_method(:pending_login_b64) { "old-retry-state" }
          raise error
        when :pending
          Provider::TradeRepublicClient::Result.new(data: { "status" => "pending", "pending_login_b64" => "old-progress" })
        else
          Provider::TradeRepublicClient::Result.new(data: {
            "status" => "ok", "session_txt" => "old-session", "account" => { "brokerage_account_id" => "DE1234" }
          })
        end
      end
      TradeRepublicItem.any_instance.stubs(:trade_republic_provider).returns(provider)

      assert_no_difference("Sync.count") do
        if action == :poll_qr_login
          post poll_qr_login_trade_republic_item_url(item), params: { challenge_ref: item.qr_challenge_ref }, as: :json
        else
          kind = action == :complete_login ? :code : :approval
          login_params = { trade_republic_login: { code: "123456" } } if kind == :code
          post public_send("#{action}_trade_republic_item_url", item, challenge_ref: item.login_challenge_ref(kind)), params: login_params, headers: { "ACCEPT" => "text/vnd.turbo-stream.html" }
        end
      end

      assert_not_nil before
      assert_equal before, item.reload.attributes
    end
  end

  test "select accounts leaves the Add Account modal for Settings at the top level" do
    families(:dylan_family).trade_republic_items.update_all(scheduled_for_deletion: true)

    get select_accounts_trade_republic_items_url, headers: { "Turbo-Frame" => "modal" }

    # A redirect would be followed inside the frame and the flash lost.
    assert_response :success
    assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", settings_providers_path
    assert_equal I18n.t("trade_republic_items.select_accounts.not_configured"), flash[:alert]
  end

  private

    def web_challenge(id, code: false, progress: nil)
      Base64.strict_encode64({ process_id: id, session_blob: progress || id,
        required_action: ("AUTHENTICATOR_VERIFICATION" if code) }.compact.to_json)
    end

    def qr_challenge(id, cookies)
      Base64.strict_encode64(JSON.generate("challenge_id" => id, "session_blob" => cookies, "expires_at" => 2.minutes.from_now.iso8601))
    end

    def qr_pending_result(pending)
      Provider::TradeRepublicClient::Result.new(data: { "status" => "pending", "pending_login_b64" => pending })
    end

    def login_poller_headers
      { "ACCEPT" => "text/vnd.turbo-stream.html", "X-Requested-With" => "XMLHttpRequest" }
    end
end
