require "test_helper"

class Provider::YahooClientIdentityTest < ActiveSupport::TestCase
  test "default chart requests use a stable honest compatible client identity" do
    saved = ENV.delete("YAHOO_FINANCE_USER_AGENT")
    saved_url = ENV.delete("YAHOO_FINANCE_URL")
    provider = Provider::YahooFinance.new
    provider.define_singleton_method(:max_retries) { 0 }
    DebugLogEntry.stubs(:capture)
    stub_request(:get, %r{https://query[12]\.finance\.yahoo\.com/v8/finance/chart/CW8\.PA}).to_return do |request|
      accepted = request.headers["User-Agent"] == "Mozilla/5.0 (compatible; Sure)" && request.uri.host == "query2.finance.yahoo.com"
      if accepted
        { status: 200, body: { chart: { result: [ { meta: { currency: "EUR", exchangeName: "PAR" }, timestamp: [ Time.utc(2026, 11, 16, 8).to_i ], indicators: { quote: [ { close: [ 706.39 ] } ] } } ], error: nil } }.to_json }
      else
        { status: 429, body: "Too Many Requests" }
      end
    end
    response = provider.fetch_security_prices(symbol: "CW8.PA", exchange_operating_mic: "XPAR", start_date: Date.new(2026, 11, 12), end_date: Date.new(2026, 11, 18))
    assert response.success?, "Rejected browser-style identity or wrong Yahoo host: #{response.error&.message}"
    assert_equal "EUR", response.data.first.currency
    assert_equal 706.39, response.data.first.price
    assert_requested :get, %r{https://query2\.finance\.yahoo\.com/v8/finance/chart/CW8\.PA}, times: 1
  ensure
    saved.nil? ? ENV.delete("YAHOO_FINANCE_USER_AGENT") : ENV["YAHOO_FINANCE_USER_AGENT"] = saved
    saved_url.nil? ? ENV.delete("YAHOO_FINANCE_URL") : ENV["YAHOO_FINANCE_URL"] = saved_url
  end

  test "all Yahoo transports share the configured client identity" do
    saved = ENV["YAHOO_FINANCE_USER_AGENT"]
    ENV["YAHOO_FINANCE_USER_AGENT"] = "SureIntegration/1.0"
    provider = Provider::YahooFinance.new
    clients = [ provider.send(:client), provider.send(:auth_client), provider.send(:health_auth_client), provider.send(:authenticated_client, "fixture-cookie"), provider.send(:health_authenticated_client, "fixture-cookie") ]
    assert_equal [ "SureIntegration/1.0" ], clients.map { |client| client.headers["User-Agent"] }.uniq
  ensure
    saved.nil? ? ENV.delete("YAHOO_FINANCE_USER_AGENT") : ENV["YAHOO_FINANCE_USER_AGENT"] = saved
  end

  test "blank optional identity and URL fall back to stable defaults" do
    saved = ENV["YAHOO_FINANCE_USER_AGENT"]
    saved_url = ENV["YAHOO_FINANCE_URL"]
    ENV["YAHOO_FINANCE_USER_AGENT"] = "  "
    ENV["YAHOO_FINANCE_URL"] = "  "
    provider = Provider::YahooFinance.new
    assert_equal "Mozilla/5.0 (compatible; Sure)", provider.send(:client).headers["User-Agent"]
    assert_equal "query2.finance.yahoo.com", provider.send(:client).url_prefix.host
  ensure
    saved.nil? ? ENV.delete("YAHOO_FINANCE_USER_AGENT") : ENV["YAHOO_FINANCE_USER_AGENT"] = saved
    saved_url.nil? ? ENV.delete("YAHOO_FINANCE_URL") : ENV["YAHOO_FINANCE_URL"] = saved_url
  end

  test "explicit Yahoo host override remains supported" do
    saved = ENV["YAHOO_FINANCE_URL"]
    ENV["YAHOO_FINANCE_URL"] = "https://query1.finance.yahoo.com"
    provider = Provider::YahooFinance.new
    assert_equal "query1.finance.yahoo.com", provider.send(:client).url_prefix.host
  ensure
    saved.nil? ? ENV.delete("YAHOO_FINANCE_URL") : ENV["YAHOO_FINANCE_URL"] = saved
  end
end
