# A local publication witness, not source evidence. Read its inputs and the
# selected holding in the same SQL snapshot as the chart.
class CoinbaseAccount::ClosedHistoryLineage
  KEY = "closed_history_publication_v1".freeze

  def self.capture_inputs(wallet, route)
    CoinbaseAccount.with_connection do |connection|
      digest = inputs_sql(account_id: connection.quote(route.account_id), link_id: connection.quote(route.link_id),
        wallet: "coinbase_accounts", origin_id: connection.quote(opening_origin_id(wallet.raw_transactions_payload)))
      CoinbaseAccount.where(id: wallet.id).pick(Arel.sql(digest))
    end
  end

  def self.record!(wallet, inputs:, holdings:, first_date:)
    days = holdings.reorder(nil).pluck(:date, Arel.sql(holding_sql("holdings"))).to_h.transform_keys(&:iso8601)
    payload = wallet.raw_transactions_payload
    witness = { "inputs" => inputs, "source" => source_digest(payload), "first_date" => first_date&.iso8601, "holdings" => days }
    wallet.update!(raw_transactions_payload: payload.merge(KEY => witness)) unless payload[KEY] == witness
  end

  # Rails decodes the optionally encrypted payload. Bind that decoded read to
  # the exact stored version checked in the chart's PostgreSQL snapshot.
  def self.read_witnesses(account_ids)
    CoinbaseAccount.joins(account_provider: :account)
      .where(account_providers: { account_id: account_ids }, accounts: { accountable_type: "Crypto", plaid_account_id: nil, simplefin_account_id: nil })
      .where(currency: CoinbaseItem::Importer::HISTORY_CURRENCIES)
      .pluck(:id, :raw_transactions_payload, Arel.sql(storage_sql("coinbase_accounts")))
      .to_h do |id, payload, storage|
        payload = {} unless payload.is_a?(Hash)
        witness = payload[KEY]
        [ id, { admitted: payload.key?(CoinbaseAccount::ActivityHistory::ROSTER_KEY), storage: storage,
          opening_origin_id: opening_origin_id(payload), publication: witness,
          source_matches: witness.is_a?(Hash) && witness["source"] == source_digest(payload) } ]
      end
  end

  def self.source_digest(payload)
    CoinbaseAccount::ActivityHistory.digest(payload.slice(CoinbaseAccount::ActivityHistory::ROSTER_KEY,
      CoinbaseAccount::BasisProjector::ANCHOR_KEY, CoinbaseItem::FxImporter::EVIDENCE_KEY, "history_scope", "roster_scope",
      "transactions_complete", "history_complete", "source_wallets", "transactions", "buys", "sells"))
  end
  private_class_method :source_digest

  def self.opening_origin_id(payload)
    anchor = payload&.fetch(CoinbaseAccount::BasisProjector::ANCHOR_KEY, nil)
    return unless anchor.is_a?(Hash)

    anchor.dig("opening", "holding", "id")
  rescue TypeError
    nil
  end
  private_class_method :opening_origin_id

  # Only interpolate trusted SQL expressions (or connection-quoted IDs). Keep
  # reporting-only edits out, but bind native economics, identities, UTC dates,
  # and accepted evidence to close/basis reconstruction.
  def self.inputs_sql(account_id:, link_id:, wallet:, origin_id:)
    digest_sql(<<~SQL.squish)
      jsonb_build_array(
        #{account_id}::uuid, #{link_id}::uuid, #{wallet}.id, #{wallet}.account_id, #{wallet}.currency,
        (SELECT jsonb_build_array(h.id, h.account_provider_id, h.security_id, h.provider_security_id, h.external_id, h.currency, h.date, h.qty)
         FROM holdings h WHERE h.account_id = #{account_id}::uuid AND h.id::text = (#{origin_id})),
        (SELECT jsonb_agg(jsonb_build_array(
          e.id, e.entryable_type, e.entryable_id, e.source, e.external_id, e.date, e.currency, e.amount,
          t.security_id, t.currency, t.qty, t.price, t.fee, t.investment_activity_label, t.extra -> 'coinbase', v.kind
        ) ORDER BY e.id)
        FROM entries e
        LEFT JOIN trades t ON e.entryable_type = 'Trade' AND t.id = e.entryable_id
        LEFT JOIN valuations v ON e.entryable_type = 'Valuation' AND v.id = e.entryable_id
        WHERE e.account_id = #{account_id}::uuid AND v.kind IS DISTINCT FROM 'current_anchor')
      )
    SQL
  end

  def self.holding_sql(table)
    digest_sql("to_jsonb(#{table}) - ARRAY['created_at', 'updated_at']")
  end

  def self.storage_sql(wallet)
    digest_sql("#{wallet}.raw_transactions_payload")
  end

  def self.digest_sql(json)
    "encode(sha256(convert_to((#{json})::text, 'UTF8')), 'hex')"
  end
  private_class_method :digest_sql
end
