require "set"
require "time"
require "timeout"

class Provider::Coinbase
  include HTTParty
  extend SslConfigurable

  class Error < StandardError; end
  class AuthenticationError < Error; end
  class RateLimitError < Error; end
  class ApiError < Error; end
  class ResourceUnavailable < ApiError; end
  class PaginationError < Error; end

  # CDP API base URL
  API_BASE_URL = "https://api.coinbase.com".freeze
  PAGE_SIZE = 100
  MAX_PAGES = 150
  MAX_PAGE_BYTES = 2 * 1024 * 1024
  MAX_RETRY_DELAY = 5

  # One shared budget per import, or per standalone paginated call.
  class PaginationBudget
    MAX_REQUESTS = 300
    MAX_BYTES = 32 * 1024 * 1024
    MAX_SECONDS = 180
    MAX_RETRIES = 2

    def initialize
      @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + MAX_SECONDS
      @requests = @bytes = @retries = 0
    end

    def remaining_time
      remaining = @deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise PaginationError, "Coinbase pagination time budget exhausted" unless remaining.positive?
      remaining
    end

    def request!
      raise PaginationError, "Coinbase pagination request budget exhausted" if @requests >= MAX_REQUESTS
      @requests += 1
    end

    def consume_bytes!(size)
      @bytes += size
      raise PaginationError, "Coinbase pagination byte budget exhausted" if @bytes > MAX_BYTES
    end

    def reserve_retry!(delay)
      return false if @retries >= MAX_RETRIES || @requests >= MAX_REQUESTS || delay >= remaining_time
      @retries += 1
      true
    end
  end

  base_uri API_BASE_URL
  default_options.merge!({ timeout: 30 }.merge(httparty_ssl_options))

  attr_reader :api_key, :api_secret

  def initialize(api_key:, api_secret:)
    @api_key = api_key
    @api_secret = api_secret
  end

  # Get current user info
  def get_user
    get("/v2/user")["data"]
  end

  # Get all accounts (wallets)
  def get_accounts(budget: PaginationBudget.new)
    # Enumerate every wallet; empty wallets count toward pagination too.
    paginated_get("/v2/accounts", limit: nil, budget: budget)
  end

  # Get single account details
  def get_account(account_id)
    get("/v2/accounts/#{account_id}")["data"]
  end

  # Get transactions for an account
  def get_transactions(account_id, limit: 100, budget: PaginationBudget.new)
    wallet_history(account_id, "transactions", limit, budget)
  end

  # Get buy transactions for an account
  def get_buys(account_id, limit: 100, budget: PaginationBudget.new)
    wallet_history(account_id, "buys", limit, budget)
  end

  # Get sell transactions for an account
  def get_sells(account_id, limit: 100, budget: PaginationBudget.new)
    wallet_history(account_id, "sells", limit, budget)
  end

  # Get deposits for an account
  def get_deposits(account_id, limit: 100)
    paginated_get("/v2/accounts/#{account_id}/deposits", limit: limit)
  end

  # Get withdrawals for an account
  def get_withdrawals(account_id, limit: 100)
    paginated_get("/v2/accounts/#{account_id}/withdrawals", limit: limit)
  end

  # Get spot price for a currency pair (e.g., "BTC-USD")
  # This is a public endpoint that doesn't require authentication
  def get_spot_price(currency_pair)
    # Use self.class.get to inherit class-level SSL and timeout defaults
    response = self.class.get("/v2/prices/#{currency_pair}/spot", timeout: 10)
    handle_response(response)["data"]
  rescue => e
    Rails.logger.warn("Coinbase: Failed to fetch spot price for #{currency_pair}: #{e.message}")
    nil
  end

  # Get spot prices for multiple currencies in USD
  # Returns hash like { "BTC" => 92520.90, "ETH" => 3200.50 }
  def get_spot_prices(currencies)
    prices = {}
    currencies.each do |currency|
      result = get_spot_price("#{currency}-USD")
      prices[currency] = result["amount"].to_d if result && result["amount"]
    end
    prices
  end

  private

    def wallet_history(account_id, resource, limit, budget)
      unless account_id.is_a?(String) && account_id.match?(/\A[A-Za-z0-9_-]{1,128}\z/)
        raise PaginationError, "Invalid Coinbase wallet ID"
      end
      paginated_get("/v2/accounts/#{account_id}/#{resource}", limit: limit, budget: budget)
    end

    def get(path, params: {})
      url = path
      url += "?#{params.to_query}" if params.any?

      # Use self.class.get to inherit class-level SSL and timeout defaults
      response = self.class.get(
        url,
        headers: auth_headers("GET", path),
        follow_redirects: false
      )

      handle_response(response)
    end

    def paginated_get(path, limit: 100, budget: PaginationBudget.new)
      unless limit.nil? || (limit.is_a?(Integer) && limit >= 0)
        raise ArgumentError, "limit must be a nonnegative integer or nil"
      end
      return [] if limit == 0

      results = []
      seen = Set.new
      target = "#{path}?limit=#{PAGE_SIZE}"

      MAX_PAGES.times do
        target, key = pagination_target(target, path)
        raise PaginationError, "Coinbase pagination loop detected" unless seen.add?(key)

        page = fetch_page(target, path, budget, first_page: seen.one?)
        rows = page.is_a?(Hash) ? page["data"] : nil
        pagination = page.is_a?(Hash) ? page["pagination"] : nil
        unless rows.is_a?(Array) && rows.size <= PAGE_SIZE && rows.all?(Hash) &&
            pagination.is_a?(Hash) && pagination.key?("next_uri")
          raise PaginationError, "Malformed Coinbase pagination response"
        end

        target = pagination["next_uri"]
        pagination_target(target, path) unless target.nil? # Also validate links on deliberately limited reads.
        results.concat(rows)
        return results.first(limit) if limit && results.size >= limit
        return results if target.nil?
      end
      raise PaginationError, "Coinbase pagination page budget exhausted"
    end

    def pagination_target(target, expected_path)
      unless target.is_a?(String) && target.bytesize <= 4096 && target.ascii_only? &&
          !target.match?(/[\x00-\x20\x7f\\]|%(?![0-9a-fA-F]{2})/)
        raise PaginationError, "Malformed Coinbase pagination target"
      end

      uri = URI.parse(target)
      if uri.absolute?
        unless uri.is_a?(URI::HTTPS) && uri.host&.downcase == "api.coinbase.com" && uri.port == 443 && !uri.userinfo
          raise PaginationError, "Foreign Coinbase pagination target"
        end
      elsif uri.host || !target.start_with?("/") || target.start_with?("//")
        raise PaginationError, "Foreign or relative Coinbase pagination target"
      end

      unless uri.path == expected_path && !uri.fragment && uri.query && !uri.query.empty?
        raise PaginationError, "Unexpected Coinbase pagination path or query"
      end
      # Compare decoded query pairs for loops, but send the original cursor unchanged.
      [ "#{uri.path}?#{uri.query}", URI.decode_www_form(uri.query).sort ]
    rescue URI::InvalidURIError, ArgumentError
      raise PaginationError, "Malformed Coinbase pagination target"
    end

    def fetch_page(target, path, budget, first_page:)
      retried = false
      loop do
        budget.request!
        body = +"".b
        response = Timeout.timeout(budget.remaining_time, PaginationError, "Coinbase pagination time budget exhausted") do
          self.class.get(target, headers: auth_headers("GET", path), follow_redirects: false,
            max_retries: 0, stream_body: true) do |fragment|
            chunk = fragment.to_s
            budget.consume_bytes!(chunk.bytesize)
            if body.bytesize + chunk.bytesize > MAX_PAGE_BYTES
              raise PaginationError, "Coinbase pagination response exceeds page byte budget"
            end
            body << chunk.b
          end
        end
        budget.remaining_time

        case response.code
        when 200..299
          return JSON.parse(body)
        when 401
          raise AuthenticationError, "Coinbase authorization failed"
        when 403, 404
          raise ResourceUnavailable, "Coinbase pagination resource unavailable: #{response.code}" if first_page
          raise ApiError, "Coinbase pagination API error: #{response.code}"
        when 429
          delay = retry_delay(response.headers["Retry-After"])
          unless !retried && delay && delay <= MAX_RETRY_DELAY && budget.reserve_retry!(delay)
            raise RateLimitError, "Coinbase rate limit exceeded (bounded retry unavailable)"
          end
          retried = true
          sleep(delay)
        else
          raise ApiError, "Coinbase pagination API error: #{response.code}"
        end
      end
    rescue JSON::ParserError
      raise PaginationError, "Malformed Coinbase pagination JSON"
    end

    def retry_delay(header)
      backoff = 1 + rand * 0.5
      return backoff if header.nil?

      seconds = header.match?(/\A\d+\z/) ? header.to_i : Time.httpdate(header) - Time.now
      [ backoff, seconds ].max
    rescue ArgumentError
      nil
    end

    # Parses a PEM EC private key, normalizing literal \n sequences to real
    # newlines. Coinbase CDP keys are often stored or pasted as a single-line
    # string with escaped newlines (e.g. copied directly from the JSON download
    # file). Both forms are accepted.
    def parse_ec_private_key(pem)
      OpenSSL::PKey::EC.new(pem.to_s.gsub('\n', "\n"))
    end

    # Generate JWT token for CDP API authentication.
    # Uses ES256 (ECDSA P-256) signing — matches the key format Coinbase CDP
    # issues. api_secret must be a PEM EC private key
    # (-----BEGIN EC PRIVATE KEY-----) either with real newlines or literal \n.
    def generate_jwt(method, path)
      private_key = parse_ec_private_key(api_secret)

      now = Time.now.to_i
      uri = "#{method} api.coinbase.com#{path}"

      # JWT header
      header = {
        alg: "ES256",
        kid: api_key,
        nonce: SecureRandom.hex(16),
        typ: "JWT"
      }

      # JWT payload
      payload = {
        sub: api_key,
        iss: "cdp",
        nbf: now,
        exp: now + 120,
        uri: uri
      }

      # Encode header and payload
      encoded_header = Base64.urlsafe_encode64(header.to_json, padding: false)
      encoded_payload = Base64.urlsafe_encode64(payload.to_json, padding: false)

      # Sign with ECDSA SHA-256
      message = "#{encoded_header}.#{encoded_payload}"
      der_sig = private_key.sign(OpenSSL::Digest::SHA256.new, message)

      # Convert DER-encoded signature to raw r||s (required by JWT spec)
      asn1 = OpenSSL::ASN1.decode(der_sig)
      r = asn1.value[0].value.to_s(2).rjust(32, "\x00")[-32..]
      s = asn1.value[1].value.to_s(2).rjust(32, "\x00")[-32..]
      encoded_signature = Base64.urlsafe_encode64(r + s, padding: false)

      "#{message}.#{encoded_signature}"
    end

    def auth_headers(method, path)
      {
        "Authorization" => "Bearer #{generate_jwt(method, path)}",
        "Content-Type" => "application/json"
      }
    end

    def handle_response(response)
      parsed = response.parsed_response

      case response.code
      when 200..299
        parsed.is_a?(Hash) ? parsed : { "data" => parsed }
      when 401
        error_msg = extract_error_message(parsed) || "Unauthorized - check your API key and secret"
        raise AuthenticationError, error_msg
      when 429
        raise RateLimitError, "Rate limit exceeded"
      else
        error_msg = extract_error_message(parsed) || "API error: #{response.code}"
        raise ApiError, error_msg
      end
    end

    def extract_error_message(parsed)
      return parsed if parsed.is_a?(String)
      return nil unless parsed.is_a?(Hash)

      parsed.dig("errors", 0, "message") || parsed["error"] || parsed["message"]
    end
end
