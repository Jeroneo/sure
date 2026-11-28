require "test_helper"

class TradeRepublicExchangeFallbackTest < ActiveSupport::TestCase
  ISIN = "DE000BASF111"
  EXCHANGES = %w[LSX BHS TUB SGL BVT].freeze
  OBSERVED_AT = "2026-01-02T12:00:00Z"

  [ [ "undated", { "price" => "90", "currency" => "EUR" } ],
    [ "missing currency", { "price" => "90", "time" => OBSERVED_AT } ],
    [ "unknown currency", { "price" => "90", "currency" => "ZZZ", "time" => OBSERVED_AT } ] ].each do |reason, invalid|
    test "skips first #{reason} mark for a dated positive verified quote and preserves bond units" do
      quote, calls = price_with_feed({ "LSX" => invalid, "BHS" => valid_mark }, category: "bonds")

      assert_equal({ "price" => "1.015", "price_currency" => "EUR", "price_observed_at" => "2026-01-02T12:00:00.000000Z", "price_source" => "ticker" }, quote)
      assert_equal %w[LSX BHS], calls
    end
  end

  test "all unusable marks yield no quote and visit each existing exchange only once" do
    feed = {
      "LSX" => valid_mark.merge("price" => "0"),
      "BHS" => valid_mark.merge("price" => "Infinity"),
      "TUB" => valid_mark.merge("price" => "-1"),
      "SGL" => valid_mark.merge("time" => "not-a-timestamp"),
      "BVT" => valid_mark.merge("currency" => "ZZZ")
    }
    quote, calls = price_with_feed(feed)

    assert_nil quote
    assert_equal EXCHANGES, calls
  end

  %i[AuthenticationRequired LoginExpired RateLimited TransientProviderError].each do |name|
    test "#{name} stops exchange fallback without probing the next feed" do
      error = Provider::TradeRepublicClient.const_get(name)
      calls = []
      assert_raises(error) do
        price_with_feed({ "LSX" => error, "BHS" => valid_mark }, calls: calls)
      end
      assert_equal [ "LSX" ], calls
    end
  end

  test "a ticker timeout falls through once per exchange and cannot cause a retry storm" do
    timeout = Provider::TradeRepublicClient::Timeout
    quote, calls = price_with_feed({ "LSX" => timeout, "BHS" => valid_mark })
    assert_equal "EUR", quote.fetch("price_currency")
    assert_equal %w[LSX BHS], calls

    quote, calls = price_with_feed(EXCHANGES.index_with(timeout))
    assert_nil quote
    assert_equal EXCHANGES, calls
  end

  private

    def valid_mark
      { "price" => "101.5", "currency" => " eur ", "time" => OBSERVED_AT }
    end

    def price_with_feed(feed, calls: [], category: "stocksAndETFs")
      client = Provider::TradeRepublicClient.new(phone_number: nil)
      socket = Object.new
      client.define_singleton_method(:subscribe) do |websocket, payload|
        raise "Unexpected socket" unless websocket.equal?(socket)
        case payload.fetch(:type)
        when "homeInstrumentExchange"
          { "exchangeId" => "lsx" } # Duplicates the first regular exchange.
        when "ticker"
          exchange = payload.fetch(:id).delete_prefix("#{ISIN}.")
          calls << exchange
          mark = feed[exchange]
          raise mark, "fixture provider failure" if mark.is_a?(Class)
          { "last" => mark }
        else
          raise "Unexpected subscription: #{payload}"
        end
      end
      [ client.send(:position_price, socket, ISIN, category), calls ]
    end
end
