# Close only exact-day dependencies on the configured free FX path. The
# generic account FX importer can gap-fill; settlement evidence may not.
class CoinbaseItem::FxImporter
  EVIDENCE_KEY = "verified_settlement_fx_v1".freeze
  EVIDENCE_SOURCE = "frankfurter".freeze
  MAX_REQUESTS = 16

  # Sales reduce units; closed balances consume acquisition costs, not sale
  # proceeds or indicative receipt prices.
  def self.historical_dependencies(history, currency:, through:)
    history.events.filter_map do |event|
      if !event.pair && event.qty.positive? && event.economic_acquisition_cost&.positive? && event.currency != currency && event.date <= through
        [ event.currency, currency, event.date ]
      end
    end.uniq
  end

  # Network reads precede the publication locks. Do not expose a successfully
  # fetched first batch if another required batch or the snapshot fails.
  def prepare(dependencies)
    @verified_rows = {}.compare_by_identity
    required = dependencies.uniq
    required.each do |from, to, date|
      unless from != to && [ from, to ].all? { |code| code.is_a?(String) && code.match?(/\A[A-Z]{3}\z/) } &&
          date.instance_of?(Date) && date <= Time.current.utc.to_date
        refuse!([ from, to, date ])
      end
    end
    # Even a positive same-date shared rate may have been gap-filled or
    # inverted by the generic importer. Only the provider's date is evidence.
    batches = required.group_by { |from, to, date| [ from, to, date.year ] }.values
    return [] if batches.empty?
    refuse!(batches.first.first) if batches.size > MAX_REQUESTS

    provider = ExchangeRate.provider
    refuse!(batches.first.first) unless provider.is_a?(Provider::Frankfurter)

    rows = batches.flat_map do |batch|
      from, to, = batch.first
      dates = batch.map(&:last)
      start_date, end_date = dates.minmax
      response = provider.fetch_exchange_rates(from: from, to: to, start_date: start_date, end_date: end_date)
      refuse!(batch.first) unless response.success?
      quoted = response.data.group_by(&:date)
      batch.map do |dependency|
        date = dependency.last
        matches = quoted.fetch(date, [])
        quote = matches.first
        unless matches.one? && quote.from == from && quote.to == to && ExchangeRate.valid_rate?(quote.rate)
          refuse!(dependency)
        end
        { from_currency: from, to_currency: to, date: date, rate: BigDecimal(quote.rate.to_s) }
      end
    end
    rows.each { |row| @verified_rows[row] = row.deep_dup }
    rows
  end

  # JSON-safe proof belongs in the governed wallet payload, not in the shared
  # cache. Copies or edits of prepared rows do not acquire source provenance.
  def evidence_for(rows)
    verified_rows(rows).map do |row|
      { "source" => EVIDENCE_SOURCE.dup, "from_currency" => row.fetch(:from_currency).dup,
        "to_currency" => row.fetch(:to_currency).dup, "date" => row.fetch(:date).iso8601,
        "rate" => row.fetch(:rate).to_s("F") }
    end
  end

  def publish!(dependencies, rows)
    verified = verified_rows(rows).index_by { |row| row.values_at(:from_currency, :to_currency, :date) }
    inserts = dependencies.uniq.map { |dependency| verified.fetch(dependency) { refuse!(dependency) } }
    # Population of the generic cache is opportunistic. Neither existing nor
    # racing shared rows affect the rate used in the governed wallet replay.
    ExchangeRate.insert_all(inserts, unique_by: %i[from_currency to_currency date]) if inserts.any?
  end

  # Refresh may fill a historical gap but may not revise retained evidence.
  # Closed replay must already have proof matching the independent response.
  def validate_retained!(retained, expected, allow_missing: false)
    return if expected.empty?

    unless retained.nil? || (retained.is_a?(Array) && retained.all? { |proof| proof.is_a?(Hash) })
      raise CoinbaseAccount::BasisProjector::ManualBasisConflict, "Coinbase settlement FX proof changed or is malformed"
    end

    by_key = Array(retained).group_by { |proof| proof.values_at("from_currency", "to_currency", "date") }
    expected.each do |proof|
      from, to, date = proof.values_at("from_currency", "to_currency", "date")
      matches = by_key.fetch([ from, to, date ], [])
      if matches.empty?
        next if allow_missing
        refuse!([ from, to, date ])
      end
      unless matches == [ proof ]
        raise CoinbaseAccount::BasisProjector::ManualBasisConflict, "Coinbase settlement FX proof changed for #{from}/#{to} on #{date}"
      end
    end
  end

  private
    def verified_rows(rows)
      rows.filter_map do |row|
        verified = @verified_rows&.[](row)
        verified if verified == row
      end.uniq
    end

    def refuse!(dependency)
      raise CoinbaseAccount::BasisProjector::MissingSettlementFx.new(*dependency)
    end
end
