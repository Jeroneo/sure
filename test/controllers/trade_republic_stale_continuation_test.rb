require "test_helper"

class TradeRepublicStaleContinuationTest < ActionDispatch::IntegrationTest
  POLLER = { "ACCEPT" => "text/vnd.turbo-stream.html", "X-Requested-With" => "XMLHttpRequest" }.freeze

  setup do
    admin = users(:family_admin)
    sign_in admin
    @item = admin.family.trade_republic_items.create!(name: "Continuation test", phone_number: "+49123456789", currency: "EUR", status: :requires_update)
  end

  [ nil, "scanned-process" ].each do |process_id|
    test "old push poll cannot act on replacement QR with process #{process_id.inspect}" do
      @item.update!(pending_login_state: state(process_id: "push-A"))
      path = poll_path
      replace_challenge(state(challenge_id: "QR-B", process_id: process_id))
      assert_refused_without_io do
        post path, headers: POLLER
        assert_response :conflict
      end
    end
  end

  test "old push poll cannot act on a new push or on one with missing reference" do
    @item.update!(pending_login_state: state(process_id: "push-A"))
    path = poll_path
    replace_challenge(state(process_id: "push-B"))
    assert_refused_without_io do
      post path, headers: POLLER
      assert_response :conflict
      post poll_login_trade_republic_item_path(@item), headers: POLLER
      assert_response :conflict
    end
  end

  test "old code form and a QR reference cannot submit to a replacement code challenge" do
    @item.update!(pending_login_state: code_state("code-A"))
    path, fields = code_form
    qr_ref = replace_challenge(state(challenge_id: "QR-1"))
    replace_challenge(code_state("code-B"))
    assert_refused_without_io do
      post path, params: fields, headers: POLLER
      assert_response :conflict
      post complete_login_trade_republic_item_path(@item), params: fields.merge("challenge_ref" => qr_ref), headers: POLLER
      assert_response :conflict
    end
  end

  test "two actual web issuances with the same broker process have different control references" do
    client = Provider::TradeRepublicClient.new(phone_number: @item.phone_number, pin: "1234")
    session = stub(login_headers: {}, cookies_blob: "{}")
    client.stubs(:new_session).returns(session)
    login = Net::HTTPOK.new("1.1", "200", "OK")
    login.stubs(:body).returns({ processId: "same-process" }.to_json)
    process = Net::HTTPOK.new("1.1", "200", "OK")
    process.stubs(:body).returns({ requiredAction: "PUSH_CONFIRMATION" }.to_json)
    session.expects(:post).with("/api/v2/auth/web/login", body: { phoneNumber: @item.phone_number, pin: "1234" }, headers: {}).twice.returns(login)
    session.expects(:get).with("/api/v2/auth/web/login/processes/same-process", headers: {}).twice.returns(process)

    replace_challenge(client.initiate_login.data.fetch("pending_login_b64"))
    stale = poll_path
    replace_challenge(client.initiate_login.data.fetch("pending_login_b64"))
    refute_equal stale, poll_path
    assert_refused_without_io do
      post stale, headers: POLLER
      assert_response :conflict
    end
  end

  test "the provider client refuses QR state at the web continuation before session IO" do
    client = Provider::TradeRepublicClient.new(phone_number: nil)
    client.expects(:new_session).never
    assert_raises(Provider::TradeRepublicClient::InvalidChallenge) do
      client.complete_login(pending_login_b64: state(challenge_id: "qr", process_id: "scanned"))
    end
  end

  test "stale QR poll and cancel cannot touch a replacement QR or code challenge" do
    ref = replace_challenge(state(challenge_id: "QR-A", qr_code_payload: "rotated"))
    [ state(challenge_id: "QR-B"), code_state("code-A") ].each do |pending|
      replace_challenge(pending)
      assert_refused_without_io do
        post poll_qr_login_trade_republic_item_path(@item), params: { challenge_ref: ref }, as: :json
        assert_response :conflict
        post cancel_qr_login_trade_republic_item_path(@item), params: { challenge_ref: ref }, as: :json
        assert_response :conflict
      end
    end
  end

  test "current push auto poll and manual button send the same reference and complete" do
    pending = state(process_id: "push-A")
    replace_challenge(pending)
    path = poll_path
    assert_match(/challenge_ref=[0-9a-f]{64}/, path)
    manual = css_select("form[action*='/poll_login']").sole
    assert_equal path, manual["action"]

    stub_continuation(:complete_login, pending, login_success)
    assert_difference "Sync.count", 1 do
      post path, headers: POLLER
      assert_response :success
    end
    assert_authenticated
  end

  test "current code form can advance to approval and cannot be reused after verification" do
    pending = code_state("code-A")
    replace_challenge(pending)
    path, fields = code_form
    assert fields.key?("challenge_ref") || path.include?("challenge_ref=")
    advanced = code_state("code-A", authenticator_verified: true)
    stub_continuation(:complete_login, pending, result("pending", "pending_login_b64" => advanced), code: "123456")
    post path, params: fields, headers: POLLER
    assert_response :success
    assert_equal advanced, @item.reload.pending_login_state

    assert_refused_without_io { post path, params: fields, headers: POLLER }
    stub_continuation(:complete_login, advanced, login_success)
    assert_difference "Sync.count", 1 do
      post poll_path, headers: POLLER
      assert_response :success
    end
    assert_authenticated
  end

  test "current QR reference survives real pending progression and completes" do
    pending = state(challenge_id: "QR-A")
    ref = replace_challenge(pending)
    progressed = state(challenge_id: "QR-A", process_id: "qr-process")
    stub_continuation(:poll_qr_login, pending, result("pending", "pending_login_b64" => progressed))
    post poll_qr_login_trade_republic_item_path(@item), params: { challenge_ref: ref }, as: :json
    assert_response :success
    assert_equal progressed, @item.reload.pending_login_state
    stub_continuation(:poll_qr_login, progressed, login_success)
    assert_difference "Sync.count", 1 do
      post poll_qr_login_trade_republic_item_path(@item), params: { challenge_ref: ref }, as: :json
      assert_response :success
    end
    assert_authenticated
  end

  %i[invalid expiry pending success throttle].each do |outcome|
    test "late push #{outcome} cannot affect a replacement challenge" do
      pending = state(process_id: "push-A")
      replace_challenge(pending)
      path = poll_path
      successor = state(challenge_id: "QR-B", process_id: "qr-process")
      client = Provider::TradeRepublicClient
      provider = Object.new
      provider.define_singleton_method(:complete_login) do |pending_login_b64:|
        raise "wrong pending state" unless pending_login_b64 == pending
        TradeRepublicItem.find(@item_id).update!(pending_login_state: successor)
        case outcome
        when :invalid then raise client::InvalidChallenge, "rejected"
        when :expiry then raise client::LoginExpired, "expired"
        when :throttle then raise client::RateLimited, "slow down"
        when :pending then client::Result.new(data: { "status" => "pending" })
        when :success then client::Result.new(data: { "status" => "ok", "session_txt" => "{}", "account" => { "brokerage_account_id" => "SEC-NEW" } })
        end
      end
      provider.instance_variable_set(:@item_id, @item.id)
      Provider::TradeRepublicClient.stubs(:new).returns(provider)
      assert_no_difference "Sync.count" do
        post path, headers: POLLER
        assert_response :no_content
        assert_equal "true", response.headers["X-Trade-Republic-Login-Superseded"]
      end
      assert_equal successor, @item.reload.pending_login_state
      assert_nil @item.session_blob
    end
  end

  private

    def state(**fields)
      Base64.strict_encode64({ session_blob: "{}", expires_at: 110.seconds.from_now.iso8601 }.merge(fields).compact.to_json)
    end

    def code_state(process_id, **fields)
      state(process_id: process_id, required_action: "AUTHENTICATOR_VERIFICATION", **fields)
    end

    def replace_challenge(pending)
      @item.update!(pending_login_state: pending)
      @item.qr_challenge_ref
    end

    def poll_path
      get settings_providers_path
      css_select("[data-trade-republic-login-url-value]").sole["data-trade-republic-login-url-value"]
    end

    def code_form
      get settings_providers_path
      form = css_select("form[action*='/complete_login']").sole
      fields = form.css("input[type='hidden']").to_h { |input| [ input["name"], input["value"] ] }
      [ form["action"], fields.merge("trade_republic_login[code]" => "123456") ]
    end

    def assert_refused_without_io
      before = @item.reload.attributes
      provider = Provider::TradeRepublicClient
      provider.any_instance.expects(:complete_login).never
      provider.any_instance.expects(:poll_qr_login).never
      assert_no_difference "Sync.count" do
        yield
      end
      assert_equal before, @item.reload.attributes
    end

    def stub_continuation(method, pending, response, **kwargs)
      Provider::TradeRepublicClient.any_instance.expects(method).with(pending_login_b64: pending, **kwargs).returns(response)
    end

    def result(status, **data)
      Provider::TradeRepublicClient::Result.new(data: data.merge("status" => status))
    end

    def login_success
      expires = (Time.current.to_i + 86_400)
      payload = Base64.urlsafe_encode64({ exp: expires }.to_json, padding: false)
      result("ok", "session_txt" => { tr_refresh: "fixture.#{payload}.signature" }.to_json,
        "account" => { "brokerage_account_id" => "SEC-NEW" })
    end

    def assert_authenticated
      @item.reload
      assert @item.ready_for_sync?
      assert_nil @item.pending_login_state
      assert_equal "SEC-NEW", @item.brokerage_account_id
      assert_in_delta 86_400, @item.session_expires_at.to_i - Time.current.to_i, 3
      assert_nil @item.pin
    end
end
