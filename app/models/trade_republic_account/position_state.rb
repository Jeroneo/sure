require "bigdecimal"
require "date"
require "digest"
require "json"
require "time"

class TradeRepublicAccount::PositionState
  VERSION = 1

  def initialize(provider_account)
    @provider_account = provider_account
  end

  def apply!(positions:, observed_at:, complete:, payload_digest:, all_positions: false)
    observed_at = timestamp!(observed_at)
    unless (complete == true || complete == false) && payload_digest.is_a?(String) && payload_digest.present?
      raise ArgumentError, "position snapshot requires completeness and a payload digest"
    end

    incoming = normalize_positions!(positions)
    # Bind the digest to broker evidence, not to the caller's replay time.
    identity = Digest::SHA256.hexdigest(JSON.generate([ complete, incoming.sort ]))

    @provider_account.with_lock do
      previous = data
      if previous["payload_digest"] == payload_digest
        unless previous["payload_identity"] == identity
          raise ArgumentError, "position snapshot digest already identifies a different observation"
        end
        next false
      end

      previous_at = previous["observed_at"] || previous["complete_observed_at"]
      next false if previous_at && Time.iso8601(previous_at) > Time.iso8601(observed_at)

      rows = previous.fetch("positions", {})
      if complete
        (rows.keys - incoming.keys).each do |id|
          rows[id].merge!("qty" => "0.0", "observed_at" => observed_at, "absent" => true)
        end
      end

      incoming.each do |id, row|
        old_row = rows[id]
        old_quote_at = old_row&.fetch("price_observed_at", nil)
        quote_at = row["price_observed_at"]
        if old_quote_at && (!quote_at || Time.iso8601(old_quote_at) > Time.iso8601(quote_at))
          row = row.merge(old_row.slice("price", "currency", "price_observed_at", "price_source"), "price_carried_forward" => true)
        end
        rows[id] = row.merge("observed_at" => observed_at)
      end

      @provider_account.update!(position_snapshot: previous.merge(
        "version" => VERSION,
        "positions" => rows,
        "observed_at" => observed_at,
        "complete_observed_at" => complete ? observed_at : previous["complete_observed_at"],
        "all_positions_observed_at" => complete && all_positions ? observed_at : previous["all_positions_observed_at"],
        "payload_digest" => payload_digest,
        "payload_identity" => identity
      ))
    end
  end

  def data
    (@provider_account.position_snapshot || {}).deep_dup
  end

  def portfolio
    data.fetch("positions", {}).transform_values { |row| BigDecimal(row.fetch("qty")) }
  end

  def record_publication!(date:, positions:, status:, partial:, fallback_positions:)
    @provider_account.with_lock do
      previous = data
      published = previous.merge(
        "published_date" => date.iso8601,
        "published_positions" => positions,
        "valuation_status" => status,
        "published_partial" => partial,
        "fallback_positions" => fallback_positions
      )
      @provider_account.update!(position_snapshot: published) unless published == previous
    end
  end

  def observed_dates(security_ids: [])
    snapshot = data
    rows = snapshot.fetch("positions", {})
    rows.keys.union(security_ids.map(&:to_s)).index_with do |id|
      observation_date(rows.dig(id, "observed_at") || snapshot["complete_observed_at"])
    end
  end

  def broker_price_current?(security_id, date:)
    quoted_at = data.dig("positions", security_id.to_s, "price_observed_at")
    !quoted_at.nil? && observation_date(quoted_at) == date
  end

  private
    def normalize_positions!(positions)
      raise ArgumentError, "positions must be an array" unless positions.is_a?(Array)

      positions.each_with_object({}) do |position, rows|
        raise ArgumentError, "a position must be a hash" unless position.is_a?(Hash)

        position = position.stringify_keys
        id = position["security_id"]
        currency = position["currency"]
        unless id.is_a?(String) && id.present? && !rows.key?(id)
          raise ArgumentError, "position requires a unique security_id"
        end
        unless (currency.nil? && position["price"].nil?) || (currency.is_a?(String) && currency.present?)
          raise ArgumentError, "a priced position requires its quote currency"
        end

        rows[id] = {
          "qty" => decimal!(position["qty"], "qty", nonnegative: true),
          "price" => optional_decimal!(position["price"], "price"),
          "currency" => currency,
          "price_observed_at" => position["price_observed_at"].nil? ? nil : timestamp!(position["price_observed_at"]),
          "cost_basis" => optional_decimal!(position["cost_basis"], "cost_basis")
        }.merge(position.slice("isin", "crypto", "price_source", "price_carried_forward"))
      end
    end

    def optional_decimal!(value, field)
      decimal!(value, field) unless value.nil?
    end

    def decimal!(value, field, nonnegative: false)
      decimal = BigDecimal(value.to_s, exception: false)
      unless decimal&.finite? && (!nonnegative || !decimal.negative?)
        raise ArgumentError, "invalid position #{field}"
      end

      return "0.0" if decimal.zero?

      # Avoid expanding large exponents into arbitrarily long fixed-point strings.
      decimal.exponent.abs <= 100 ? decimal.to_s("F") : decimal.to_s
    end

    def timestamp!(value)
      time = if value.is_a?(Time)
        value.to_time
      elsif value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:[.,]\d+)?(?:Z|[+-]\d{2}:?\d{2})\z/)
        DateTime.iso8601(value).to_time
      else
        raise ArgumentError, "observation time must be a Time or ISO 8601 timestamp with an offset"
      end
      utc = time.getutc
      utc.iso8601(utc.nsec.zero? ? 0 : 9)
    end

    def observation_date(value)
      Time.iso8601(value).utc.to_date unless value.nil?
    end
end
