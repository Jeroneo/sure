class Balance::ChartSeriesBuilder
  # Trend normally supplies zero for a missing previous amount. A gain can
  # instead be explicitly unknown, so omit the comparison when either endpoint
  # is unavailable. Keep Series' display rounding for real comparisons.
  class GainsSeries < Series
    def trend
      super unless values.first&.value.nil? || values.last&.value.nil?
    end
  end
  private_constant :GainsSeries

  def initialize(account_ids:, currency:, period: Period.last_30_days, interval: nil,
                 favorable_direction: "up", account_active_until_dates: {}, strict_currency_conversion: false)
    @strict_currency_conversion = strict_currency_conversion
    @account_ids = account_ids
    @currency = currency
    @period = period
    @interval = interval
    @favorable_direction = favorable_direction
    @account_active_until_dates = account_active_until_dates.compact
      .transform_keys(&:to_s)
      .transform_values { |date| date.to_date.iso8601 }
  end

  def balance_series
    build_series_for(:end_balance)
  rescue => e
    Rails.logger.error "Balance series error: #{e.message} for accounts #{@account_ids}"
    raise
  end

  def cash_balance_series
    build_series_for(:end_cash_balance)
  rescue => e
    Rails.logger.error "Cash balance series error: #{e.message} for accounts #{@account_ids}"
    raise
  end

  def holdings_balance_series
    build_series_for(:end_holdings_balance)
  rescue => e
    Rails.logger.error "Holdings balance series error: #{e.message} for accounts #{@account_ids}"
    raise
  end

  # An open Coinbase position with unknown economic basis makes the whole day's
  # total unavailable. Other providers retain their legacy missing-basis behavior.
  def gains_series
    values = gains_query_data.map do |datum|
      current = Money.new(datum.end_gains, currency) unless datum.end_gains.nil?
      previous = Money.new(datum.start_gains, currency) unless datum.start_gains.nil?
      trend = if current && previous
        Trend.new(current: current, previous: previous, favorable_direction: favorable_direction)
      end
      Series::Value.new(
        date: datum.date,
        date_formatted: Series.format_date(datum.date),
        value: current,
        trend: trend
      )
    end

    GainsSeries.new(
      start_date: period.start_date,
      end_date: period.end_date,
      interval: interval,
      values: values,
      favorable_direction: favorable_direction
    )
  rescue => e
    Rails.logger.error "Gains series error: #{e.message} for accounts #{@account_ids}"
    raise
  end

  private
    attr_reader :account_ids, :currency, :period, :favorable_direction, :account_active_until_dates

    def interval
      @interval || period.interval
    end

    # Builds a balance series for a balance column and its matching start column.
    def build_series_for(column)
      values = query_data.map do |datum|
        if @strict_currency_conversion && datum[:missing_currency].present?
          raise Money::ConversionError.new(from_currency: datum[:missing_currency], to_currency: currency, date: datum.date)
        end
        # Map column names to their start equivalents
        previous_column = case column
        when :end_balance then :start_balance
        when :end_cash_balance then :start_cash_balance
        when :end_holdings_balance then :start_holdings_balance
        end

        Series::Value.new(
          date: datum.date,
          date_formatted: Series.format_date(datum.date),
          value: Money.new(datum.send(column), currency),
          trend: Trend.new(
            current: Money.new(datum.send(column), currency),
            previous: Money.new(datum.send(previous_column), currency),
            favorable_direction: favorable_direction
          )
        )
      end

      Series.new(
        start_date: period.start_date,
        end_date: period.end_date,
        interval: interval,
        values: values,
        favorable_direction: favorable_direction
      )
    end

    def query_data
      @query_data ||= Balance.find_by_sql([
        query,
        {
          account_ids: account_ids,
          target_currency: currency,
          start_date: period.start_date,
          end_date: period.end_date,
          interval: interval,
          sign_multiplier: sign_multiplier,
          account_active_until_dates_json: account_active_until_dates.to_json
        }
      ])
    rescue => e
      Rails.logger.error "Query data error: #{e.message} for accounts #{account_ids}, period #{period.start_date} to #{period.end_date}"
      raise
    end

    # Executes the gains query and memoizes the per-date rows
    # (date, end_gains, start_gains) used to build the gains series.
    def gains_query_data
      @gains_query_data ||= Balance.find_by_sql([
        gains_query,
        {
          account_ids: account_ids,
          target_currency: currency,
          start_date: period.start_date,
          end_date: period.end_date,
          interval: interval,
          open_utc_date: Time.current.utc.to_date,
          coinbase_witnesses_json: CoinbaseAccount::ClosedHistoryLineage.read_witnesses(account_ids).to_json,
          account_active_until_dates_json: account_active_until_dates.to_json
        }
      ])
    rescue => e
      Rails.logger.error "Gains query data error: #{e.message} for accounts #{account_ids}, period #{period.start_date} to #{period.end_date}"
      raise
    end

    # Since the query aggregates the *net* of assets - liabilities, this means that if we're looking at
    # a single liability account, we'll get a negative set of values.  This is not what the user expects
    # to see.  When favorable direction is "down" (i.e. liability, decrease is "good"), we need to invert
    # the values by multiplying by -1.
    def sign_multiplier
      favorable_direction == "down" ? -1 : 1
    end

    def balance_rate_sql
      @strict_currency_conversion ? "CASE WHEN accounts.currency = :target_currency THEN 1 WHEN er.rate > 0 THEN er.rate END" : "COALESCE(er.rate, 1)"
    end

    def query
      <<~SQL
        WITH dates AS (
          SELECT generate_series(DATE :start_date, DATE :end_date, :interval::interval)::date AS date
          UNION DISTINCT
          SELECT :end_date::date  -- Ensure end date is included
        ),
        account_windows AS (
          SELECT
            account_window.account_id::uuid AS account_id,
            account_window.active_until_date::date AS active_until_date
          FROM jsonb_each_text(CAST(:account_active_until_dates_json AS jsonb))
            AS account_window(account_id, active_until_date)
        ),
        selected_accounts AS (
          SELECT accounts.*, account_windows.active_until_date
          FROM accounts
          LEFT JOIN account_windows ON account_windows.account_id = accounts.id
          WHERE accounts.id = ANY(array[:account_ids]::uuid[])
        )
        SELECT
          d.date,
          MIN(accounts.currency) FILTER (
            WHERE accounts.currency <> :target_currency
              AND last_bal.end_balance <> 0 AND (er.rate IS NULL OR er.rate <= 0)
          ) AS missing_currency,
          -- Use flows_factor: already handles asset (+1) vs liability (-1)
          COALESCE(SUM(last_bal.end_balance * last_bal.flows_factor * #{balance_rate_sql} * :sign_multiplier::integer), 0) AS end_balance,
          COALESCE(SUM(last_bal.end_cash_balance * last_bal.flows_factor * #{balance_rate_sql} * :sign_multiplier::integer), 0) AS end_cash_balance,
          -- Holdings only for assets (flows_factor = 1)
          COALESCE(SUM(
            CASE WHEN last_bal.flows_factor = 1
              THEN last_bal.end_non_cash_balance
              ELSE 0
            END * #{balance_rate_sql} * :sign_multiplier::integer
          ), 0) AS end_holdings_balance,
          -- Previous balances
          COALESCE(SUM(last_bal.start_balance * last_bal.flows_factor * #{balance_rate_sql} * :sign_multiplier::integer), 0) AS start_balance,
          COALESCE(SUM(last_bal.start_cash_balance * last_bal.flows_factor * #{balance_rate_sql} * :sign_multiplier::integer), 0) AS start_cash_balance,
          COALESCE(SUM(
            CASE WHEN last_bal.flows_factor = 1
              THEN last_bal.start_non_cash_balance
              ELSE 0
            END * #{balance_rate_sql} * :sign_multiplier::integer
          ), 0) AS start_holdings_balance
        FROM dates d
        LEFT JOIN selected_accounts accounts
          ON accounts.active_until_date IS NULL OR d.date <= accounts.active_until_date
        LEFT JOIN LATERAL (
          SELECT b.end_balance,
                 b.end_cash_balance,
                 b.end_non_cash_balance,
                 b.start_balance,
                 b.start_cash_balance,
                 b.start_non_cash_balance,
                 b.flows_factor
          FROM balances b
          WHERE b.account_id = accounts.id
            AND b.currency = accounts.currency
            AND b.date <= d.date
          ORDER BY b.date DESC
          LIMIT 1
        ) last_bal ON TRUE
        LEFT JOIN LATERAL (
          SELECT COALESCE(
            (SELECT er.rate
             FROM exchange_rates er
             WHERE er.from_currency = accounts.currency
               AND er.to_currency = :target_currency
               AND er.date <= d.date
             ORDER BY er.date DESC
             LIMIT 1),
            (SELECT er.rate
             FROM exchange_rates er
             WHERE er.from_currency = accounts.currency
               AND er.to_currency = :target_currency
               AND er.date > d.date
             ORDER BY er.date ASC
             LIMIT 1)
          ) AS rate
        ) er ON TRUE
        GROUP BY d.date
        ORDER BY d.date
      SQL
    end

    # Mirrors the balance query structure: for each date in the series, find the latest
    # holding snapshot per (account, security) on or before that date (LOCF), convert to
    # the target currency, and aggregate unrealized gains (amount - cost_basis * qty).
    # Holdings only exist on asset accounts, so no liability sign handling is needed.
    def gains_query
      lineage = CoinbaseAccount::ClosedHistoryLineage
      inputs = lineage.inputs_sql(account_id: "accounts.id", link_id: "coinbase.link_id", wallet: "coinbase",
        origin_id: "coinbase.witness ->> 'opening_origin_id'")

      <<~SQL
        WITH dates AS (
          SELECT generate_series(DATE :start_date, DATE :end_date, :interval::interval)::date AS date
          UNION DISTINCT
          SELECT :end_date::date  -- Ensure end date is included
        ),
        account_windows AS (
          SELECT
            account_window.account_id::uuid AS account_id,
            account_window.active_until_date::date AS active_until_date
          FROM jsonb_each_text(CAST(:account_active_until_dates_json AS jsonb))
            AS account_window(account_id, active_until_date)
        ),
        selected_accounts AS MATERIALIZED (
          SELECT accounts.*, account_windows.active_until_date,
            coinbase.link_id IS NOT NULL AS exclusive_coinbase,
            coinbase.witness -> 'publication' AS closed_publication,
            (coinbase.witness ->> 'admitted' = 'true' OR coinbase.storage_changed) AS admitted_coinbase,
            CASE WHEN NOT coinbase.storage_changed AND coinbase.witness ->> 'source_matches' = 'true' THEN
              coinbase.witness -> 'publication' ->> 'inputs' = #{inputs}
            END AS closed_inputs_match
          FROM accounts
          LEFT JOIN account_windows ON account_windows.account_id = accounts.id
          LEFT JOIN LATERAL (
            -- Set-based equivalent of Account::Linkable#exclusive_coinbase_crypto_wallet?.
            SELECT ap.id AS link_id, ca.id, ca.account_id, ca.currency, evidence.witness,
              (evidence.witness IS NULL OR (evidence.witness ->> 'storage') IS DISTINCT FROM #{lineage.storage_sql("ca")}) AS storage_changed
            FROM account_providers ap
            JOIN coinbase_accounts ca ON ca.id = ap.provider_id
            JOIN coinbase_items ci ON ci.id = ca.coinbase_item_id
            LEFT JOIN LATERAL (
              SELECT CAST(:coinbase_witnesses_json AS jsonb) -> ca.id::text AS witness
            ) evidence ON TRUE
            WHERE accounts.accountable_type = 'Crypto'
              AND accounts.plaid_account_id IS NULL AND accounts.simplefin_account_id IS NULL
              AND ap.account_id = accounts.id AND ap.provider_type = 'CoinbaseAccount'
              AND ci.family_id = accounts.family_id AND ca.currency IN ('BTC', 'ETH', 'SOL')
              AND NOT EXISTS (
                SELECT 1 FROM account_providers other
                WHERE other.account_id = accounts.id AND other.id <> ap.id
              )
          ) coinbase ON TRUE
          WHERE accounts.id = ANY(array[:account_ids]::uuid[])
        ),
        accepted_position_activity AS (
          -- A parent may publish trades and the current poll before the child
          -- can publish closes. Use accepted legs only to detect missing data,
          -- not to reconstruct historical quantities, marks, or basis.
          SELECT e.account_id, t.security_id, MIN(e.date) AS first_date
          FROM selected_accounts a
          JOIN entries e ON e.account_id = a.id
          JOIN trades t ON t.id = e.entryable_id
          WHERE a.exclusive_coinbase AND e.entryable_type = 'Trade' AND e.source = 'coinbase'
            AND e.date <= :end_date
            AND t.extra #> '{coinbase,cashless_wallet}' = 'true'::jsonb
            AND t.extra #>> '{coinbase,accepted_facts_v1,quantity}' ~ '[1-9]'
          GROUP BY e.account_id, t.security_id
        ),
        account_securities AS (
          SELECT h.account_id, h.security_id
          FROM holdings h
          WHERE h.account_id = ANY(array[:account_ids]::uuid[])
          UNION
          SELECT account_id, security_id FROM accepted_position_activity
        ),
        daily_gains AS (
          SELECT
            d.date,
            CASE WHEN BOOL_OR(accounts.exclusive_coinbase AND (
                          (d.date >= activity.first_date AND last_h.date IS DISTINCT FROM d.date)
                          OR last_h.retained_closed_observation
                          OR (last_h.qty <> 0 AND last_h.cost_basis IS NULL)
                          OR (d.date < :open_utc_date
                              AND (accounts.admitted_coinbase OR accounts.closed_publication ->> 'inputs' IS NOT NULL OR activity.first_date IS NOT NULL)
                              AND (d.date >= activity.first_date OR last_h.date = d.date OR last_h.qty <> 0
                                   OR d.date::text >= (accounts.closed_publication ->> 'first_date'))
                              AND (accounts.closed_inputs_match IS NOT TRUE OR last_h.date IS DISTINCT FROM d.date
                                   OR last_h.digest IS NULL
                                   OR last_h.digest IS DISTINCT FROM (accounts.closed_publication -> 'holdings' ->> d.date::text)))
                          OR (last_h.currency <> :target_currency AND native.gain <> 0 AND fx.usable_rate IS NULL)
                      ))
              THEN NULL
              ELSE COALESCE(SUM(
                CASE
                  WHEN accounts.exclusive_coinbase AND native.gain <> 0
                  THEN native.gain * CASE WHEN last_h.currency = :target_currency THEN 1 ELSE fx.usable_rate END
                  WHEN accounts.exclusive_coinbase THEN 0
                  WHEN last_basis.cost_basis IS NOT NULL
                  THEN (last_h.amount - (last_basis.cost_basis * last_h.qty)) * COALESCE(er.rate, 1)
                  ELSE 0
                END
              ), 0)
            END AS gains
          FROM dates d
          LEFT JOIN selected_accounts accounts
            ON accounts.active_until_date IS NULL OR d.date <= accounts.active_until_date
          LEFT JOIN account_securities sec ON sec.account_id = accounts.id
          LEFT JOIN accepted_position_activity activity
            ON activity.account_id = sec.account_id AND activity.security_id = sec.security_id
          LEFT JOIN LATERAL (
            -- A retained observation can occupy the canonical holding key for a
            -- closed day. Neither the stale mark nor the balance alone provides
            -- the closed quantity and basis needed for a gain on such a day.
            SELECT h.date, h.amount, h.qty, h.currency,
              CASE WHEN accounts.exclusive_coinbase AND d.date < :open_utc_date AND h.date = d.date
                THEN #{lineage.holding_sql("h")} END AS digest,
              CASE
                WHEN h.cost_basis_locked OR h.cost_basis > 0 THEN h.cost_basis
                -- Coinbase replay publishes a known economic zero as calculated.
                -- A generic zero or a carried row is not a verified basis.
                WHEN h.cost_basis = 0 AND h.cost_basis_source = 'calculated'
                  AND h.date = d.date AND activity.first_date <= h.date THEN h.cost_basis
              END AS cost_basis,
              (h.date < :open_utc_date AND (
                h.account_provider_id IS NOT NULL OR h.provider_security_id IS NOT NULL OR h.external_id IS NOT NULL
                OR h.cost_basis_locked OR h.security_locked OR h.cost_basis_source = 'manual'
                OR (h.cost_basis IS NOT NULL AND h.cost_basis_source IS NULL)
              )) AS retained_closed_observation
            FROM holdings h
            WHERE h.account_id = accounts.id
              AND h.security_id = sec.security_id
              AND h.date <= d.date
              AND (NOT accounts.exclusive_coinbase OR h.currency = accounts.currency)
            ORDER BY h.date DESC
            LIMIT 1
          ) last_h ON TRUE
          -- Cost basis is looked up separately from the latest row that has a usable one:
          -- gap-filled holding rows (weekends, price-history gaps) are persisted without
          -- cost_basis even though the position and basis are unchanged, so the basis is
          -- carried forward from the last real snapshot for ordinary accounts.
          -- For Coinbase, a new unsupported acquisition can invalidate an old basis.
          LEFT JOIN LATERAL (
            SELECT h2.cost_basis
            FROM holdings h2
            WHERE NOT accounts.exclusive_coinbase AND h2.account_id = accounts.id
              AND h2.security_id = sec.security_id
              AND h2.date <= d.date
              AND h2.cost_basis IS NOT NULL
              AND (h2.cost_basis_locked OR h2.cost_basis > 0)
            ORDER BY h2.date DESC
            LIMIT 1
          ) last_basis ON TRUE
          LEFT JOIN LATERAL (
            SELECT COALESCE(
              (SELECT er.rate
               FROM exchange_rates er
               WHERE er.from_currency = last_h.currency
                 AND er.to_currency = :target_currency
                 AND er.date <= d.date
               ORDER BY er.date DESC
               LIMIT 1),
              (SELECT er.rate
               FROM exchange_rates er
               WHERE er.from_currency = last_h.currency
                 AND er.to_currency = :target_currency
                 AND er.date > d.date
               ORDER BY er.date ASC
               LIMIT 1)
            ) AS rate
          ) er ON TRUE
          LEFT JOIN LATERAL (
            SELECT CASE WHEN last_h.qty <> 0 THEN last_h.amount - last_h.cost_basis * last_h.qty END AS gain
          ) native ON TRUE
          LEFT JOIN LATERAL (
            SELECT CASE WHEN er.rate > 0 AND er.rate < 'Infinity'::numeric THEN er.rate END AS usable_rate
          ) fx ON TRUE
          GROUP BY d.date
        )
        SELECT
          dg.date,
          dg.gains AS end_gains,
          LAG(dg.gains, 1, dg.gains) OVER (ORDER BY dg.date) AS start_gains
        FROM daily_gains dg
        ORDER BY dg.date
      SQL
    end
end
