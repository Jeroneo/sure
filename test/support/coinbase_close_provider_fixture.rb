class CoinbaseCloseProviderFixture
  include WebMock::API

  BASE_URL = "https://data-api.binance.vision".freeze
  attr_reader :request

  def initialize
    @closes = {}
    provider = Provider::BinancePublic.new
    provider.stubs(:base_url).returns(BASE_URL)
    provider.stubs(:throttle_request)
    Security.any_instance.stubs(:price_data_provider).returns(provider)

    @request = stub_request(:get, "#{BASE_URL}/api/v3/klines").with(query: hash_including(interval: "1d")).to_return do |request|
      params = request.uri.query_values
      window = Integer(params.fetch("startTime"))..Integer(params.fetch("endTime"))
      rows = @closes.fetch(params.fetch("symbol"), {}).sort.filter_map do |timestamp, price|
        [ timestamp, price, price, price, price ] if window.cover?(timestamp)
      end
      { body: rows.to_json }
    end
  end

  def record(symbol, closes)
    rows = (@closes[symbol] ||= {})
    closes.each do |date, price|
      rows[date.to_time(:utc).to_i * 1000] = price.to_s.dup.freeze
    end
  end

  module PortfolioCreator
    private
      def setup_roster
        super
        @close_provider_fixture = CoinbaseCloseProviderFixture.new
        @securities.each_value { |security| security.update!(offline: false) }
      end

      def quotes(wallet, first, prices)
        # Capture the creator's inputs before it writes the cache. The HTTP
        # fixture must never source a close from Security::Price.
        symbol = "#{self.class::SOURCE_CURRENCIES.fetch(wallet)}EUR"
        closes = prices.each_with_index.to_h { |price, i| [ day(first + i), price ] }
        @close_provider_fixture.record(symbol, closes)
        super
      end
  end

  # Attach only to the original diagnostic's instances. Rails alone discovers
  # the test class; support neither requires it nor defines another test class.
  ActiveSupport::TestCase.setup do
    extend PortfolioCreator if self.class.name == "CoinbasePortfolioHistoryTest"
  end
end
