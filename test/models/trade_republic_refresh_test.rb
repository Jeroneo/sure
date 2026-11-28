require "test_helper"

class TradeRepublicRefreshTest < ActiveSupport::TestCase
  include TradeRepublicSessionTestHelper

  {
    "rate limit" => [ 429, {}, Provider::TradeRepublicClient::RateLimited ],
    "WAF rejection" => [ 403, { errorCode: "WAF_REQUIRED" }, Provider::TradeRepublicClient::WafRequired ],
    "request timeout" => [ 408, {}, Provider::TradeRepublicClient::Timeout ]
  }.each do |label, (status, body, error)|
    test "refresh #{label} does not turn a valid stored session into a reconnect" do
      item = trade_republic_items(:configured_item)
      item.update!(status: :good, session_blob: trade_republic_session_blob(expires_at: 1.hour.from_now))
      stub_request(:get, "https://api.traderepublic.com/api/v1/auth/web/session")
        .to_return(status: status, body: JSON.generate(body), headers: { "Retry-After" => "0" })
      stub_request(:get, "https://api.traderepublic.com/api/v2/auth/account").to_return(status: 401, body: "{}")

      assert_raises(error) do
        TradeRepublicItem::Syncer.new(item).perform_sync(item.syncs.create!)
      end

      assert item.reload.good?
      assert_not_requested :get, "https://api.traderepublic.com/api/v2/auth/account"
    end
  end

  %w[refresh account].each do |endpoint|
    test "genuine 401 on #{endpoint} still requires authentication" do
      item = trade_republic_items(:configured_item)
      item.update!(status: :good, session_blob: trade_republic_session_blob(expires_at: 1.hour.from_now))
      refresh_request = stub_request(:get, "https://api.traderepublic.com/api/v1/auth/web/session")
        .to_return(status: endpoint == "refresh" ? 401 : 200, body: "{}")
      account_request = stub_request(:get, "https://api.traderepublic.com/api/v2/auth/account")
        .to_return(status: 401, body: "{}")

      assert_raises Provider::TradeRepublicClient::AuthenticationRequired do
        TradeRepublicItem::Syncer.new(item).perform_sync(item.syncs.create!)
      end
      assert_requested refresh_request, times: 1
      assert_requested account_request, times: endpoint == "account" ? 1 : 0
      assert item.reload.requires_update?
      assert item.needs_login?
    end

    test "ambiguous JSON 403 on #{endpoint} fails sync without requiring reconnect" do
      item = trade_republic_items(:configured_item)
      expires_at = 1.hour.from_now.change(usec: 0)
      session_blob = trade_republic_session_blob(expires_at: expires_at)
      item.update!(status: :good, session_blob: session_blob)
      accounts_before = item.trade_republic_accounts.order(:id).map(&:attributes)
      # An unrecognized error code is not evidence that credentials expired.
      # Neither account-shaped data nor a replacement cookie on a 403 may be imported.
      body = JSON.generate(errorCode: "BACKEND_POLICY", securitiesAccountNumber: "REJECTED", currency: "EUR")
      later_cookie = JSON.parse(trade_republic_session_blob(expires_at: expires_at + 1.day)).fetch("tr_refresh")
      forbidden = { status: 403, body: body, headers: { "Content-Type" => "application/json", "Set-Cookie" => "tr_refresh=#{later_cookie}; HttpOnly" } }
      refresh_request = stub_request(:get, "https://api.traderepublic.com/api/v1/auth/web/session")
        .to_return(endpoint == "refresh" ? forbidden : { status: 200, body: "{}" })
      account_request = stub_request(:get, "https://api.traderepublic.com/api/v2/auth/account").to_return(forbidden)
      Provider::TradeRepublicWebsocket.expects(:new).never
      sync = item.syncs.create!

      assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) do
        TradeRepublicItem::Syncer.new(item).perform_sync(sync)
      end

      assert_requested refresh_request, times: 1
      assert_requested account_request, times: endpoint == "account" ? 1 : 0
      assert_equal "provider_error", sync.reload.sync_stats.dig("errors", 0, "category")
      assert item.reload.good?
      refute item.needs_login?
      assert item.ready_for_sync?
      assert_equal session_blob, item.session_blob
      assert_equal expires_at, item.session_expires_at
      assert_equal accounts_before, item.trade_republic_accounts.order(:id).map(&:attributes)
    end
  end

  {
    "Cloudflare challenge header" => [ "", { "Cf-Mitigated" => "challenge" } ],
    "AWS challenge header" => [ "", { "X-Amzn-Waf-Action" => "challenge" } ],
    "HTML content type" => [ "Access denied", { "Content-Type" => "text/html; charset=UTF-8" } ],
    "HTML body without headers" => [ "<!DOCTYPE html><html><title>Access denied</title></html>", {} ]
  }.each do |label, (body, headers)|
    test "#{label} on 403 stays typed on both refresh and account requests" do
      item = trade_republic_items(:configured_item)
      item.update!(status: :good, session_blob: trade_republic_session_blob(expires_at: 1.hour.from_now))
      refresh_url = "https://api.traderepublic.com/api/v1/auth/web/session"
      account_url = "https://api.traderepublic.com/api/v2/auth/account"

      stub_request(:get, refresh_url).to_return(status: 403, body: body, headers: headers)
      assert_raises(Provider::TradeRepublicClient::WafRequired) { item.import_latest_data }
      assert_not_requested :get, account_url

      stub_request(:get, refresh_url).to_return(status: 200, body: "{}")
      request = stub_request(:get, account_url).to_return(status: 403, body: body, headers: headers)
      assert_raises(Provider::TradeRepublicClient::WafRequired) do
        TradeRepublicItem::Syncer.new(item).perform_sync(item.syncs.create!)
      end
      assert_requested request, times: 1
      assert item.reload.good?
    end
  end

  test "prelogin absence of a session does not block a QR challenge" do
    session = Provider::TradeRepublicSession.new(phone_number: nil, pin: nil)
    stub_request(:get, "https://api.traderepublic.com/api/v1/auth/web/session").to_return(status: 401, body: "{}")
    stub_request(:post, "https://api.traderepublic.com/api/v2/auth/web/login/qr-challenges").to_return(status: 200, body: "{}")

    assert_equal "200", session.post("/api/v2/auth/web/login/qr-challenges", body: nil).code
  end

  test "prelogin ambiguous 403 stops before requesting a QR challenge" do
    session = Provider::TradeRepublicSession.new(phone_number: nil, pin: nil)
    stub_request(:get, "https://api.traderepublic.com/api/v1/auth/web/session")
      .to_return(status: 403, body: JSON.generate(errorCode: "BACKEND_POLICY"))
    challenge = stub_request(:post, "https://api.traderepublic.com/api/v2/auth/web/login/qr-challenges")
      .to_return(status: 200, body: "{}")

    assert_raises(Provider::TradeRepublicClient::ProviderUnavailable) do
      session.post("/api/v2/auth/web/login/qr-challenges", body: nil)
    end
    assert_not_requested challenge
  end

  test "successful refresh uses renewed access cookie without extending the refresh expiry" do
    expires_at = 1.hour.from_now.change(usec: 0)
    session = Provider::TradeRepublicSession.new(phone_number: nil, pin: nil, session_blob: trade_republic_session_blob(expires_at: expires_at))
    stub_request(:get, "https://api.traderepublic.com/api/v1/auth/web/session")
      .to_return(status: 200, body: "{}", headers: { "Set-Cookie" => "tr_session=renewed-access-cookie; HttpOnly" })
    stub_request(:get, "https://api.traderepublic.com/api/v2/auth/account")
      .with { |request| request.headers["Cookie"].include?("tr_session=renewed-access-cookie") }
      .to_return(status: 200, body: "{}")

    assert_equal "200", session.get("/api/v2/auth/account").code
    assert_equal expires_at, session.expires_at
  end
end
