require "test_helper"
require "ostruct"

class ExchangeRateTest < ActiveSupport::TestCase
  include ProviderTestHelper

  setup do
    @provider = mock

    ExchangeRate.stubs(:provider).returns(@provider)
  end

  test "finds rate in DB" do
    existing_rate = exchange_rates(:one)

    @provider.expects(:fetch_exchange_rate).never

    assert_equal existing_rate, ExchangeRate.find_or_fetch_rate(
                                              from: existing_rate.from_currency,
                                              to: existing_rate.to_currency,
                                              date: existing_rate.date
                                            )
  end

  test "fetches rate from provider without cache" do
    ExchangeRate.delete_all

    provider_response = provider_success_response(
      OpenStruct.new(
        from: "USD",
        to: "EUR",
        date: Date.current,
        rate: 1.2
      )
    )

    @provider.expects(:fetch_exchange_rate).returns(provider_response)

    assert_no_difference "ExchangeRate.count" do
      assert_equal 1.2, ExchangeRate.find_or_fetch_rate(from: "USD", to: "EUR", date: Date.current, cache: false).rate
    end
  end

  test "fetches rate from provider with cache" do
    ExchangeRate.delete_all

    provider_response = provider_success_response(
      OpenStruct.new(
        from: "USD",
        to: "EUR",
        date: Date.current,
        rate: 1.2
      )
    )

    @provider.expects(:fetch_exchange_rate).returns(provider_response)

    assert_difference "ExchangeRate.count", 1 do
      assert_equal 1.2, ExchangeRate.find_or_fetch_rate(from: "USD", to: "EUR", date: Date.current, cache: true).rate
    end
  end

  test "returns nil on provider error" do
    provider_response = provider_error_response(StandardError.new("Test error"))

    @provider.expects(:fetch_exchange_rate).returns(provider_response)

    assert_nil ExchangeRate.find_or_fetch_rate(from: "USD", to: "EUR", date: Date.current, cache: true)
  end

  test "cache-only point and batch lookups accept exact and recent prior rates but refuse missing rates" do
    date = Date.current
    ExchangeRate.where(from_currency: %w[CHF GBP JPY], to_currency: "EUR").delete_all
    exact = ExchangeRate.create!(from_currency: "CHF", to_currency: "EUR", date: date, rate: "0.8")
    prior = ExchangeRate.create!(from_currency: "GBP", to_currency: "EUR", date: date - 5, rate: "1.2")
    ExchangeRate.create!(from_currency: "JPY", to_currency: "EUR", date: date - 6, rate: "0.01")
    ExchangeRate.create!(from_currency: "JPY", to_currency: "EUR", date: date + 1, rate: "0.02")
    ExchangeRate.expects(:provider).never

    ExchangeRate.with_cached_rates do
      assert_equal exact, ExchangeRate.find_or_fetch_rate(from: "CHF", to: "EUR", date: date, cache: false)
      assert_equal prior, ExchangeRate.find_or_fetch_rate(from: "GBP", to: "EUR", date: date)
      assert_equal({ "CHF" => exact.rate, "GBP" => prior.rate }, ExchangeRate.rates_for(%w[CHF GBP CHF], to: "EUR", date: date))
      assert_raises ExchangeRate::Provided::MissingCachedRate do
        ExchangeRate.rates_for(%w[CHF JPY], to: "EUR", date: date)
      end
    end
  end

  test "cache-only scopes nest and restore ordinary fetching after a refusal" do
    date = Date.current
    ExchangeRate.where(from_currency: "CHF", to_currency: "EUR").delete_all
    pair = { from: "CHF", to: "EUR", date: date }
    response = provider_success_response(OpenStruct.new(**pair, rate: 0.8))
    @provider.expects(:fetch_exchange_rate).with(**pair).twice.returns(response)

    assert_raises ExchangeRate::Provided::MissingCachedRate do
      ExchangeRate.with_cached_rates do
        assert_raises ExchangeRate::Provided::MissingCachedRate do
          ExchangeRate.with_cached_rates { Money.new(100, "CHF").exchange_to("EUR", date: date) }
        end
        # A separate thread can fetch without weakening the enclosing scope.
        reader = Thread.new { ExchangeRate.find_or_fetch_rate(**pair, cache: false) }
        assert reader.join(5), "ordinary FX lookup did not finish"
        assert_equal 0.8, reader.value.rate
        ExchangeRate.find_or_fetch_rate(**pair)
      ensure
        reader&.kill&.join if reader&.alive?
      end
    end

    assert_equal({ "CHF" => 0.8 }, ExchangeRate.rates_for([ "CHF" ], to: "EUR", date: date))
    assert_equal 0.8, ExchangeRate.find_by!(from_currency: "CHF", to_currency: "EUR", date: date).rate
  end

  test "reuses nearest cached rate within lookback window instead of calling provider" do
    # Simulate a rate saved under Friday's date when Saturday is requested
    friday = 1.day.ago.to_date
    ExchangeRate.create!(from_currency: "USD", to_currency: "JPY", date: friday, rate: 150.5)

    saturday = Date.current

    @provider.expects(:fetch_exchange_rate).never

    result = ExchangeRate.find_or_fetch_rate(from: "USD", to: "JPY", date: saturday)
    assert_equal 150.5, result.rate
    assert_equal friday, result.date
  end

  test "does not reuse cached rate outside lookback window" do
    old_date = (ExchangeRate::NEAREST_RATE_LOOKBACK_DAYS + 1).days.ago.to_date
    ExchangeRate.create!(from_currency: "USD", to_currency: "JPY", date: old_date, rate: 140.0)

    provider_response = provider_success_response(
      OpenStruct.new(from: "USD", to: "JPY", date: Date.current, rate: 155.0)
    )

    @provider.expects(:fetch_exchange_rate).returns(provider_response)

    result = ExchangeRate.find_or_fetch_rate(from: "USD", to: "JPY", date: Date.current)
    assert_equal 155.0, result.rate
  end

  test "rejects rates that cannot convert an amount" do
    [ 0, -1.2, Float::NAN, Float::INFINITY ].each do |value|
      rate = ExchangeRate.new(from_currency: "CHF", to_currency: "CNY", date: Date.current, rate: value)

      assert_not rate.valid?, "expected a rate of #{value.inspect} to be rejected"
      assert rate.errors.of_kind?(:rate, :greater_than)
    end
  end

  # The importer writes with upsert_all, which skips model validations.
  test "database rejects a zero rate written without validations" do
    assert_raises ActiveRecord::CheckViolation do
      ExchangeRate.upsert_all(
        [ { from_currency: "CHF", to_currency: "CNY", date: Date.current, rate: 0 } ],
        unique_by: %i[from_currency to_currency date]
      )
    end
  end

  # Infinity only exists for numeric on PostgreSQL 14+ and satisfies `rate > 0`,
  # so the constraint excludes it with a text comparison instead.
  test "database rejects an infinite rate written without validations" do
    assert_raises ActiveRecord::CheckViolation do
      ExchangeRate.upsert_all(
        [ { from_currency: "CHF", to_currency: "CNY", date: Date.current, rate: Float::INFINITY } ],
        unique_by: %i[from_currency to_currency date]
      )
    end
  end
end
