# frozen_string_literal: true

require "test_helper"
require "base64"
require "json"
require "openssl"

class Provider::CoinbaseTest < ActiveSupport::TestCase
  TEST_API_KEY = "organizations/test-org/apiKeys/test-key-id".freeze

  # JWT base64url parts omit padding — add the correct amount before decoding.
  def jwt_decode_part(str)
    pad = (4 - str.length % 4) % 4
    Base64.urlsafe_decode64(str + ("=" * pad))
  end

  setup do
    # Generate a fresh P-256 (prime256v1) key per run so no private key material
    # is ever committed to the repo — avoids hardcoded-secret scanner findings.
    ec = OpenSSL::PKey::EC.generate("prime256v1")
    @test_key_multiline = ec.to_pem
    # Simulate the common CDP "JSON paste" format where newlines are escaped as \n.
    @test_key_single_line = @test_key_multiline.gsub("\n", '\n')

    @provider = Provider::Coinbase.new(api_key: TEST_API_KEY, api_secret: @test_key_multiline)
    @provider_escaped = Provider::Coinbase.new(api_key: TEST_API_KEY, api_secret: @test_key_single_line)
  end

  # --- wallet pagination ---

  test "get_accounts discovers funded BTC beyond the first 100 wallets" do
    wallets = Array.new(129) { |n| { "id" => "wallet-#{n}", "balance" => { "currency" => n == 128 ? "BTC" : "ETH", "amount" => n == 128 ? "1" : "0" } } }
    stub_wallet_pages(wallets)

    result = @provider.get_accounts

    assert_equal 129, result.size
    assert_equal wallets, result
    assert_equal "BTC", result.last.dig("balance", "currency")
  end

  test "get_accounts has no replacement 500 wallet ceiling" do
    wallets = Array.new(601) { |n| { "id" => "wallet-#{n}" } }
    stub_wallet_pages(wallets)

    assert_equal wallets, @provider.get_accounts
  end

  test "get_accounts handles an empty wallet list" do
    stub_wallet_pages([])

    assert_empty @provider.get_accounts
  end

  test "get_transactions retains the default total limit of 100" do
    rows = Array.new(129) { |n| { "id" => "transaction-#{n}" } }
    stub_wallet_pages(rows, path: "/v2/accounts/wallet-id/transactions")

    assert_equal rows.first(100), @provider.get_transactions("wallet-id")
  end

  test "get_transactions preserves an explicit limit" do
    rows = Array.new(10) { |n| { "id" => "transaction-#{n}" } }
    stub_wallet_pages(rows, path: "/v2/accounts/wallet-id/transactions")

    assert_equal rows.first(3), @provider.get_transactions("wallet-id", limit: 3)
  end

  test "get_accounts propagates a later page authentication failure" do
    path = "/v2/accounts"
    stub_request(:get, "https://api.coinbase.com#{path}?limit=100")
      .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { data: Array.new(100) { |n| { id: "wallet-#{n}" } }, pagination: { next_uri: "#{path}?starting_after=last" } }.to_json)
    stub_request(:get, "https://api.coinbase.com#{path}?starting_after=last")
      .to_return(status: 401, headers: { "Content-Type" => "application/json" }, body: { errors: [ { message: "Unauthorized" } ] }.to_json)

    assert_raises(Provider::Coinbase::AuthenticationError) { @provider.get_accounts }
  end

  test "complete transaction mode fetches beyond 5000 and signs the path without its query" do
    path = "/v2/accounts/wallet-id/transactions"
    rows = Array.new(5_101) { |n| { "id" => "transaction-#{n}" } }
    stub_wallet_pages(rows, path: path, page_size: 100)
    continuation = stub_request(:get, "https://api.coinbase.com#{path}?starting_after=51").with { |request|
      token = request.headers.fetch("Authorization").delete_prefix("Bearer ")
      JSON.parse(jwt_decode_part(token.split(".")[1]))["uri"] == "GET api.coinbase.com#{path}"
    }.to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { data: rows.last(1), pagination: { next_uri: nil } }.to_json)

    assert_equal rows, @provider.get_transactions("wallet-id", limit: nil)
    assert_requested continuation, times: 1
  end

  test "a foreign, cross-wallet, or malformed continuation is refused before dispatch" do
    path = "/v2/accounts/wallet-id/transactions"
    [ "https://elsewhere.example#{path}?starting_after=a", "//api.coinbase.com#{path}?starting_after=a",
      "/v2/accounts/another/transactions?starting_after=a", "#{path}?starting_after=%zz", false ].each do |next_uri|
      stub_page("#{path}?limit=100", next_uri: next_uri)
      assert_raises(Provider::Coinbase::PaginationError) { @provider.get_transactions("wallet-id", limit: nil) }
    end
  end

  test "a repeated continuation raises instead of returning a partial result" do
    path = "/v2/accounts"
    stub_page("#{path}?limit=100", next_uri: "https://api.coinbase.com#{path}?starting_after=a&limit=100")
    repeated = stub_page("#{path}?starting_after=a&limit=100", next_uri: "#{path}?limit=100&starting_after=%61")

    assert_match(/loop/i, assert_raises(Provider::Coinbase::PaginationError) { @provider.get_accounts }.message)
    assert_requested repeated, times: 1
  end

  test "refuses malformed rather than terminal pagination and does not follow redirects" do
    path = "https://api.coinbase.com/v2/accounts?limit=100"
    stub_request(:get, path).to_return(status: 200, body: { data: [] }.to_json)
    assert_raises(Provider::Coinbase::PaginationError) { @provider.get_accounts }

    stub_request(:get, path).to_return(status: 302, headers: { "Location" => "https://elsewhere.example" })
    assert_raises(Provider::Coinbase::ApiError) { @provider.get_accounts }
  end

  test "bounded 429 retry keeps the cursor and signs each attempt again" do
    path = "/v2/accounts"
    stub_page("#{path}?limit=100", next_uri: "#{path}?starting_after=a")
    tokens = []
    second_page = stub_request(:get, "https://api.coinbase.com#{path}?starting_after=a").with { |r|
      tokens << r.headers.fetch("Authorization")
      true
    }.to_return({ status: 429, headers: { "Retry-After" => "2" } },
      { status: 200, body: { data: [ { id: "later" } ], pagination: { next_uri: nil } }.to_json })
    @provider.expects(:sleep).with(2).once

    assert_equal [ { "id" => "later" } ], @provider.get_accounts
    assert_equal 2, tokens.uniq.size
    assert_requested second_page, times: 2
  end

  test "refuses excessive Retry-After without retrying" do
    request = stub_request(:get, "https://api.coinbase.com/v2/accounts?limit=100")
      .to_return(status: 429, headers: { "Retry-After" => "90" })
    @provider.expects(:sleep).never

    assert_raises(Provider::Coinbase::RateLimitError) { @provider.get_accounts }
    assert_requested request, times: 1
  end

  test "a second 429 on the same page is terminal" do
    request = stub_request(:get, "https://api.coinbase.com/v2/accounts?limit=100")
      .to_return(status: 429, headers: { "Retry-After" => "2" })
    @provider.expects(:sleep).with(2).once

    assert_raises(Provider::Coinbase::RateLimitError) { @provider.get_accounts }
    assert_requested request, times: 2
  end

  test "refuses a continuing chain at the page budget" do
    path = "/v2/accounts"
    Provider::Coinbase::MAX_PAGES.times do |i|
      query = i.zero? ? "limit=100" : "starting_after=#{i}"
      stub_page("#{path}?#{query}", next_uri: "#{path}?starting_after=#{i + 1}")
    end

    assert_match(/page budget/, assert_raises(Provider::Coinbase::PaginationError) { @provider.get_accounts }.message)
  end

  test "refuses an oversized page before parsing JSON" do
    request = stub_request(:get, "https://api.coinbase.com/v2/accounts?limit=100")
      .to_return(status: 200, body: " " * (Provider::Coinbase::MAX_PAGE_BYTES + 1))

    assert_match(/byte budget/, assert_raises(Provider::Coinbase::PaginationError) { @provider.get_accounts }.message)
    assert_requested request, times: 1
  end

  def stub_page(target, next_uri:)
    stub_request(:get, "https://api.coinbase.com#{target}")
      .to_return(status: 200, body: { data: [], pagination: { next_uri: next_uri } }.to_json)
  end

  def stub_wallet_pages(rows, path: "/v2/accounts", page_size: 25)
    pages = rows.each_slice(page_size).to_a
    pages = [ [] ] if pages.empty?
    pages.each_with_index do |page, index|
      current = index.zero? ? "#{path}?limit=100" : "#{path}?starting_after=#{index}"
      following = index + 1 < pages.size ? "#{path}?starting_after=#{index + 1}" : nil
      stub_request(:get, "https://api.coinbase.com#{current}")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { data: page, pagination: { next_uri: following } }.to_json)
    end
  end

  # --- parse_ec_private_key ---

  test "parse_ec_private_key accepts real-newline PEM" do
    key = @provider.send(:parse_ec_private_key, @test_key_multiline)
    assert_instance_of OpenSSL::PKey::EC, key
  end

  test "parse_ec_private_key accepts escaped-newline PEM (JSON paste format)" do
    key = @provider.send(:parse_ec_private_key, @test_key_single_line)
    assert_instance_of OpenSSL::PKey::EC, key
  end

  # --- generate_jwt structure ---

  test "generate_jwt produces a three-part JWT" do
    jwt = @provider.send(:generate_jwt, "GET", "/v2/user")
    parts = jwt.split(".")
    assert_equal 3, parts.length, "JWT must have header.payload.signature"
  end

  test "generate_jwt header has alg ES256" do
    jwt = @provider.send(:generate_jwt, "GET", "/v2/user")
    header = JSON.parse(jwt_decode_part(jwt.split(".").first))
    assert_equal "ES256", header["alg"]
  end

  test "generate_jwt header has kid matching api_key" do
    jwt = @provider.send(:generate_jwt, "GET", "/v2/user")
    header = JSON.parse(jwt_decode_part(jwt.split(".").first))
    assert_equal TEST_API_KEY, header["kid"]
  end

  test "generate_jwt payload includes required CDP claims" do
    jwt = @provider.send(:generate_jwt, "GET", "/v2/user")
    payload = JSON.parse(jwt_decode_part(jwt.split(".")[1]))

    assert_equal TEST_API_KEY, payload["sub"]
    assert_equal "cdp", payload["iss"]
    assert_equal "GET api.coinbase.com/v2/user", payload["uri"]
    assert payload["nbf"].is_a?(Integer)
    assert payload["exp"].is_a?(Integer)
    assert_equal 120, payload["exp"] - payload["nbf"]
  end

  test "generate_jwt signature is 64 bytes (raw r||s for ES256)" do
    jwt = @provider.send(:generate_jwt, "GET", "/v2/user")
    sig_bytes = Base64.urlsafe_decode64(jwt.split(".").last + "==")
    assert_equal 64, sig_bytes.bytesize, "ES256 JWT signature must be exactly 64 bytes (r||s)"
  end

  test "generate_jwt works with escaped-newline PEM key" do
    jwt = @provider_escaped.send(:generate_jwt, "GET", "/v2/user")
    header = JSON.parse(Base64.urlsafe_decode64(jwt.split(".").first + "=="))
    assert_equal "ES256", header["alg"]
  end

  test "generate_jwt signature is verifiable with the corresponding public key" do
    jwt = @provider.send(:generate_jwt, "GET", "/v2/user")
    encoded_header, encoded_payload, encoded_sig = jwt.split(".")

    public_key = OpenSSL::PKey::EC.new(@test_key_multiline)
    message = "#{encoded_header}.#{encoded_payload}"

    # Re-encode raw r||s signature back to DER for OpenSSL verification
    sig_bytes = Base64.urlsafe_decode64(encoded_sig + "==")
    r = OpenSSL::BN.new(sig_bytes[0, 32], 2)
    s = OpenSSL::BN.new(sig_bytes[32, 32], 2)
    der_sig = OpenSSL::ASN1::Sequence([ OpenSSL::ASN1::Integer(r), OpenSSL::ASN1::Integer(s) ]).to_der

    assert public_key.verify(OpenSSL::Digest::SHA256.new, der_sig, message),
      "JWT signature must verify against the EC public key"
  end
end
