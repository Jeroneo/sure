# Imports wallet/account data from Coinbase API.
class CoinbaseItem::Importer
  class IncompleteSnapshot < Provider::Coinbase::Error; end

  HISTORY_CURRENCIES = %w[BTC ETH SOL].freeze
  SOURCE_COMPOSITION = { "BTC" => { "BTC" => 1 }.freeze, "ETH" => { "ETH" => 2, "ETH2" => 1 }.freeze,
    "SOL" => { "SOL" => 2 }.freeze }.freeze
  ROSTER_KEY = CoinbaseAccount::ActivityHistory::ROSTER_KEY

  attr_reader :coinbase_item, :coinbase_provider

  def initialize(coinbase_item, coinbase_provider:)
    @coinbase_item = coinbase_item
    @coinbase_provider = coinbase_provider
  end

  # Explicit admission is a map of primary wallet ID => reviewed { source ID => currency }.
  # Listing-based discovery never installs a pin. The optional materializer
  # runs after staging but inside the same publication savepoint.
  def import(admitted_roster: nil)
    baseline = coinbase_item.updated_at
    routes = CoinbaseAccount.publication_routes(coinbase_item)
    budget = Provider::Coinbase::PaginationBudget.new
    wallets = coinbase_provider.get_accounts(budget: budget)
    validate_wallets!(wallets)

    groups = history_groups(wallets)
    roster_pins = roster_pins_for(groups, admitted_roster)
    if block_given? && groups.any? && roster_pins.empty?
      raise IncompleteSnapshot, "Coinbase financial publication requires an admitted six-source roster"
    end
    grouped_ids = groups.values.flatten.map { |wallet| wallet.fetch("id") }.to_set
    local_metadata = {}
    fx_dependencies_by_wallet = {}
    anchor_key = CoinbaseAccount::BasisProjector::ANCHOR_KEY
    fx_key = CoinbaseItem::FxImporter::EVIDENCE_KEY
    today = Time.current.utc.to_date
    snapshots = groups.map do |anchor, members|
      primary = members.find { |wallet| wallet["id"] == anchor.account_id }
      previous = anchor.raw_transactions_payload || {}
      local_metadata[anchor.account_id] = previous.slice(anchor_key, ROSTER_KEY, fx_key)
      wallet_id, attributes = snapshot(primary, members, budget, complete: true, previous: previous, roster_pin: roster_pins[anchor.account_id])
      if roster_pins.key?(anchor.account_id) && Account::VISIBLE_STATUSES.include?(anchor.account.status)
        target = attributes[:raw_payload].dig("native_balance", "currency") || anchor.account.currency
        history = activity_history(attributes.fetch(:raw_transactions_payload), primary, target)
        current = CoinbaseAccount::BasisProjector.new(history, quantity: attributes[:current_balance], currency: target)
          .settlement_fx_dependencies(opening: previous[anchor_key]&.fetch("opening"))
        historical = CoinbaseItem::FxImporter.historical_dependencies(history, currency: anchor.account.currency, through: today)
        fx_dependencies_by_wallet[wallet_id] = historical | current
      end
      [ wallet_id, attributes ]
    end
    ungrouped = wallets.reject { |wallet| grouped_ids.include?(wallet["id"]) }
    linked_ids = coinbase_item.coinbase_accounts.joins(:account_provider).pluck(:account_id).to_set
    previous_histories = coinbase_item.coinbase_accounts.where(account_id: ungrouped.filter_map { |wallet|
      wallet["id"] if HISTORY_CURRENCIES.include?(currency(wallet))
    }).pluck(:account_id, :raw_transactions_payload).to_h
    ungrouped.each do |wallet|
      code = currency(wallet)
      next if quantity(wallet).zero? && code != "USD" && !linked_ids.include?(wallet["id"])

      previous = previous_histories[wallet["id"]] || {}
      complete = HISTORY_CURRENCIES.include?(code) && !linked_ids.include?(wallet["id"])
      snapshots << snapshot(wallet, [ wallet ], budget, complete: complete, previous: previous)
    end

    marks = (block_given? || roster_pins.any?) ? prepare_marks(snapshots, routes, ordinary: block_given?) : {}
    fx_importer = CoinbaseItem::FxImporter.new
    fx_dependencies = fx_dependencies_by_wallet.values.flatten(1).uniq
    fx_rows = fx_importer.prepare(fx_dependencies)
    if roster_pins.any?
      evidence = fx_importer.evidence_for(fx_rows).index_by { |proof| proof.values_at("from_currency", "to_currency", "date") }
      snapshots.each do |wallet_id, attributes|
        next unless fx_dependencies_by_wallet.key?(wallet_id)

        proofs = fx_dependencies_by_wallet.fetch(wallet_id).map do |from, to, date|
          evidence.fetch([ from, to, date.iso8601 ]).deep_dup
        end
        fx_importer.validate_retained!(local_metadata.fetch(wallet_id)[fx_key], proofs, allow_missing: true)
        attributes.fetch(:raw_transactions_payload)[fx_key] = proofs
      end
    end
    coinbase_item.with_lock(requires_new: true) do
      if coinbase_item.updated_at != baseline
        raise IncompleteSnapshot, "Coinbase item changed while fetching its snapshot; refresh again"
      end
      locked_wallets, locked_accounts = CoinbaseAccount.lock_publication_routes!(coinbase_item, routes)
      validate_prepared_marks!(snapshots, marks, locked_accounts)
      wallets_by_source = locked_wallets.values.index_by(&:account_id)
      staged = snapshots.map do |wallet_id, attributes|
        wallet = wallets_by_source[wallet_id] || CoinbaseAccount.new(coinbase_item: coinbase_item, account_id: wallet_id)
        [ wallet, checked_snapshot_attributes(wallet, attributes, local_metadata.fetch(wallet_id, {}), anchor_key) ]
      end
      # Guard every complete linked history before any FX or cache write,
      # including routes a financial materializer would skip or never see.
      reconcile_staged_history!(staged, local_metadata, locked_accounts, routes)
      fx_importer.publish!(fx_dependencies, fx_rows)
      # Advance the publication revision even when only transactions changed.
      coinbase_item.upsert_coinbase_snapshot!(wallets)
      coinbase_item.touch unless coinbase_item.saved_change_to_updated_at?
      staged.each do |wallet, attributes|
        wallet.update!(attributes)
        locked_wallets[wallet.id] = wallet
      end
      if marks.keys.any? { |route| HISTORY_CURRENCIES.include?(route.asset) }
        self.class.require_admitted_history!(locked_wallets.values, routes, family_id: coinbase_item.family_id)
      end
      yield marks.map { |route, mark| [ locked_wallets.fetch(route.wallet_id), locked_accounts.fetch(route.account_id), route, mark ] } if block_given?
    end
    { success: true, accounts_imported: snapshots.size, accounts_failed: 0 }
  rescue Provider::Coinbase::Error, CoinbaseAccount::ActivityHistory::Invalid, CoinbaseAccount::ActivityWriter::Conflict,
    CoinbaseAccount::BasisProjector::ManualBasisConflict => e
    DebugLogEntry.capture(category: "provider_sync_error", level: "error", message: e.message,
      source: "CoinbaseItem::Importer", provider_key: "coinbase", family_id: coinbase_item.family_id,
      metadata: { coinbase_item_id: coinbase_item.id, error_class: e.class.name })
    raise
  end

  # Direct modern replay must read the exact same admissible cohort, not
  # merely a self-consistent pin on one primary.
  def self.require_admitted_history!(wallets, routes, family_id:)
    history = CoinbaseAccount::ActivityHistory
    pins = wallets.each_with_object({}) do |wallet, result|
      payload = wallet.raw_transactions_payload || {}
      next unless payload.key?(ROSTER_KEY)

      route = routes.find { |candidate| candidate.wallet_id == wallet.id }
      members = Array(payload["source_wallets"]).map { |row| [ row.fetch("id"), row.dig("balance", "currency") || row.dig("currency", "code") ] }
      pin = history.roster_pin(primary: wallet.account_id, asset: wallet.currency, members: members.to_h)
      unless payload["roster_scope"] == history::ADMITTED_ROSTER_SCOPE && payload["history_scope"] == history::TRANSACTION_HISTORY_SCOPE &&
          payload["transactions_complete"] == true && members.size == members.to_h.size && payload[ROSTER_KEY] == pin &&
          route&.exclusive && route.family_id == family_id && (routes.map(&:source_id) & members.to_h.keys) == [ wallet.account_id ]
        raise IncompleteSnapshot, "Coinbase history does not match its admitted source roster and primary links"
      end
      result[wallet.account_id] = pin
    end
    validate_exact_roster!(pins)
    governed_routes = routes.select { |route| HISTORY_CURRENCIES.include?(route.asset) }
    unless governed_routes.map(&:source_id).sort == pins.keys.sort && routes.none? { |route| route.asset == "ETH2" }
      raise IncompleteSnapshot, "Coinbase admitted roster does not match the dedicated primary links"
    end
    pins
  end

  def self.validate_exact_roster!(pins)
    assets = pins.values.map { |pin| pin.fetch("asset") }
    sources = pins.values.flat_map { |pin| pin.fetch("members").keys }
    unless assets.sort == HISTORY_CURRENCIES.sort && sources.uniq.size == 6 &&
        pins.values.all? { |pin| pin.fetch("members").values.tally == SOURCE_COMPOSITION.fetch(pin.fetch("asset")) }
      raise IncompleteSnapshot, "Coinbase financial publication requires an admitted roster with three primaries and exactly six sources"
    end
  end

  private

    def checked_snapshot_attributes(wallet, attributes, expected, anchor_key)
      previous = wallet.raw_transactions_payload || {}
      fx_key = CoinbaseItem::FxImporter::EVIDENCE_KEY
      if expected.except(fx_key) != previous.slice(anchor_key, ROSTER_KEY)
        raise IncompleteSnapshot, "Coinbase roster or opening anchor changed while fetching its snapshot; refresh again"
      end
      if expected.slice(fx_key) != previous.slice(fx_key)
        raise IncompleteSnapshot, "Coinbase settlement FX proof changed while fetching its snapshot; refresh again"
      end
      payload = attributes[:raw_transactions_payload]
      return attributes unless payload

      attributes.merge(raw_transactions_payload: previous.slice(anchor_key, fx_key, CoinbaseAccount::ClosedHistoryLineage::KEY).merge(payload))
    end

    def reconcile_staged_history!(staged, local_metadata, accounts, routes)
      routes_by_wallet = routes.index_by(&:wallet_id)
      staged.each do |wallet, attributes|
        next unless local_metadata.key?(wallet.account_id) # Only dedicated complete histories, not discovery/preview rows.

        route = routes_by_wallet.fetch(wallet.id)
        account = accounts.fetch(route.account_id)
        incoming = CoinbaseAccount.new(attributes.merge(account_id: wallet.account_id))
        currency = CoinbaseAccount::HoldingsProcessor.new(incoming, account: account, link_id: route.link_id, locked: true).native_currency
        payload = attributes.fetch(:raw_transactions_payload)
        history = CoinbaseAccount::ActivityHistory.new(payload, primary: wallet.account_id, asset: route.asset, currency: currency)
        if payload[ROSTER_KEY] && (anchor = payload[CoinbaseAccount::BasisProjector::ANCHOR_KEY])
          CoinbaseAccount::BasisProjector.new(history, quantity: incoming.current_balance, currency: currency)
            .settlement_fx_dependencies(opening: anchor.fetch("opening"))
        end
        CoinbaseAccount::ActivityWriter.new(account: account, wallet: wallet.account_id, asset: route.asset)
          .reconcile(history.events, completed_transaction_identities: history.completed_transaction_identities)
      end
    end

    def prepare_marks(snapshots, routes, ordinary:)
      by_source = snapshots.to_h
      routes.each_with_object({}) do |route, marks|
        next unless route.eligible?(coinbase_item.family_id) && by_source.key?(route.source_id)
        next unless ordinary || HISTORY_CURRENCIES.include?(route.asset)

        attributes = by_source.fetch(route.source_id)
        unless attributes.fetch(:currency) == route.asset
          raise IncompleteSnapshot, "Coinbase linked wallet asset changed while fetching its snapshot"
        end
        staged_wallet = CoinbaseAccount.new(attributes.merge(account_id: route.source_id))
        account = Account.find(route.account_id)
        marks[route] = CoinbaseAccount::HoldingsProcessor.new(staged_wallet, account: account, link_id: route.link_id)
          .prepare_mark(coinbase_provider, governed: HISTORY_CURRENCIES.include?(route.asset))
      end
    end

    def validate_prepared_marks!(snapshots, marks, accounts)
      by_source = snapshots.to_h
      marks.each do |route, mark|
        wallet = CoinbaseAccount.new(by_source.fetch(route.source_id).merge(account_id: route.source_id))
        CoinbaseAccount::HoldingsProcessor.new(wallet, account: accounts.fetch(route.account_id), link_id: route.link_id,
          mark: mark, locked: true).validate_prepared_mark!
      end
    end

    def validate_wallets!(wallets)
      ids = Set.new
      wallets.each do |wallet|
        id = wallet["id"]
        unless id.is_a?(String) && id.match?(/\A[A-Za-z0-9_-]{1,128}\z/) && ids.add?(id) && currency(wallet).present?
          raise IncompleteSnapshot, "Invalid or duplicate Coinbase wallet identity"
        end
      end
    end

    def history_groups(wallets)
      linked = coinbase_item.coinbase_accounts.joins(:account).includes(:account).to_a
      wallets_by_currency = wallets.group_by { |wallet| currency(wallet) }
      links_by_currency = linked.group_by(&:currency)
      linked_ids = linked.map(&:account_id).to_set

      HISTORY_CURRENCIES.each_with_object({}) do |code, groups|
        owners = links_by_currency.fetch(code, [])
        next if owners.empty?
        raise IncompleteSnapshot, "Ambiguous linked Coinbase #{code} wallets" if owners.many?

        anchor = owners.first
        account = anchor.account
        previous_ids = Array(anchor.raw_transactions_payload&.dig("source_wallets")).map { |wallet| wallet["id"] }
        unless account.exclusive_coinbase_crypto_wallet? && account.family_id == coinbase_item.family_id
          raise IncompleteSnapshot, "Coinbase #{code} history no longer has a dedicated account" if previous_ids.many?
          next
        end

        members = wallets_by_currency.fetch(code, [])
        if code == "ETH"
          if links_by_currency.fetch("ETH2", []).any?
            raise IncompleteSnapshot, "Legacy ETH2 wallet has a separate Coinbase link"
          end
          members += wallets_by_currency.fetch("ETH2", [])
        end

        member_ids = members.map { |wallet| wallet["id"] }.to_set
        unless member_ids.include?(anchor.account_id) && (member_ids & linked_ids) == Set[anchor.account_id]
          raise IncompleteSnapshot, "Missing primary or conflicting source wallet for Coinbase #{code}"
        end

        unless previous_ids.all? { |id| member_ids.include?(id) }
          raise IncompleteSnapshot, "Missing previously imported source wallet for Coinbase #{code}"
        end
        groups[anchor] = members
      end
    end

    def roster_pins_for(groups, admitted_roster)
      primaries = groups.keys.map(&:account_id)
      retained_primaries = coinbase_item.coinbase_accounts.filter_map { |wallet| wallet.account_id if wallet.raw_transactions_payload&.key?(ROSTER_KEY) }
      unless (retained_primaries - primaries).empty? && (admitted_roster.nil? ||
          (admitted_roster.is_a?(Hash) && admitted_roster.keys.to_set == primaries.to_set && primaries.any?))
        raise IncompleteSnapshot, "Coinbase admitted roster does not match the dedicated primary links"
      end

      pins = groups.each_with_object({}) do |(anchor, members), result|
        primary = anchor.account_id
        asset = anchor.currency
        previous = anchor.raw_transactions_payload || {}
        retained = previous[ROSTER_KEY]
        requested = CoinbaseAccount::ActivityHistory.roster_pin(primary:, asset:, members: admitted_roster.fetch(primary)) if admitted_roster
        if previous.key?(ROSTER_KEY) && (!retained || (requested && requested != retained))
          raise IncompleteSnapshot, "Coinbase admitted roster cannot be replaced by routine import; review the source change"
        end
        next unless (pin = retained || requested)

        observed = members.to_h { |wallet| [ wallet.fetch("id"), currency(wallet) ] }
        unless pin == CoinbaseAccount::ActivityHistory.roster_pin(primary:, asset:, members: observed)
          raise IncompleteSnapshot, "Coinbase #{asset} source roster changed; review missing or unexpected sources"
        end
        result[primary] = pin
      end
      self.class.validate_exact_roster!(pins) if pins.any? || admitted_roster
      pins
    end

    def snapshot(primary, members, budget, complete:, previous:, roster_pin: nil)
      currency_code = currency(primary)
      # A primary-only fiat value isn't authoritative for a multi-wallet quantity.
      raw_primary = members.many? ? primary.except("native_balance") : primary
      attributes = {
        name: primary["name"] || currency_code,
        currency: currency_code,
        current_balance: members.sum { |wallet| quantity(wallet) },
        account_type: primary["type"],
        account_status: primary["status"] || "active",
        provider: "coinbase",
        raw_payload: raw_primary,
        institution_metadata: {
          "name" => "Coinbase",
          "domain" => "coinbase.com",
          "crypto_name" => primary.dig("currency", "name"),
          "crypto_code" => currency_code,
          "crypto_type" => primary.dig("currency", "type")
        }
      }

      if complete
        attributes[:raw_transactions_payload] = transaction_history(primary, members, budget, previous, roster_pin:)
      elsif attributes[:current_balance].positive?
        preview = legacy_preview(primary, budget)
        attributes[:raw_transactions_payload] = preview if preview
      end
      [ primary.fetch("id"), attributes ]
    end

    def transaction_history(primary, members, budget, previous, roster_pin:)
      rows = members.flat_map do |wallet|
        source_rows(coinbase_provider.get_transactions(wallet.fetch("id"), limit: nil, budget: budget), wallet)
      end
      payload = {
        "transactions" => rows.sort_by { |row| [ transaction_time(row), row["id"], row["source_wallet_id"] ] },
        "source_wallets" => members,
        "history_scope" => CoinbaseAccount::ActivityHistory::TRANSACTION_HISTORY_SCOPE,
        "roster_scope" => roster_pin ? CoinbaseAccount::ActivityHistory::ADMITTED_ROSTER_SCOPE : CoinbaseAccount::ActivityHistory::OBSERVED_ROSTER_SCOPE,
        "transactions_complete" => true,
        "fetched_at" => Time.current.iso8601(6)
      }
      payload[ROSTER_KEY] = roster_pin if roster_pin
      supplement_settlements(payload, primary, members, budget, previous)
      payload
    end

    def source_rows(rows, wallet)
      rows.group_by do |row|
        id = row["id"]
        unless id.is_a?(String) && id.match?(/\A[A-Za-z0-9_-]{1,128}\z/) &&
            %w[source_wallet_id source_currency linked_legacy_order].none? { |key| row.key?(key) }
          raise IncompleteSnapshot, "Invalid Coinbase source identity or provenance fields"
        end
        id
      end.values.map do |same_id|
        raise IncompleteSnapshot, "Conflicting Coinbase source rows in one wallet" unless same_id.uniq.one?
        same_id.first.merge("source_wallet_id" => wallet.fetch("id"), "source_currency" => currency(wallet))
      end
    end

    def supplement_settlements(payload, primary, members, budget, previous)
      retail = payload.fetch("transactions").select { |row| %w[buy sell].include?(row["type"]) }
      return if retail.empty?

      # Settlement candidacy doesn't depend on the linked account's currency:
      # authoritative totals/fees must provide their own units.
      retail_payload = payload.merge("transactions" => retail)
      history = activity_history(retail_payload, primary, nil)
      cutoff = previous.dig(CoinbaseAccount::BasisProjector::ANCHOR_KEY, "opening", "cutoff")
      cutoff = Time.iso8601(cutoff) if cutoff
      candidates = history.settlement_detail_candidates.reject { |event| cutoff && event.time <= cutoff }
      grouped = candidates.group_by { |event| [ event.wallet_id, event.type ] }
      current = history.events.group_by { |event| [ event.wallet_id, event.type ] }
      wallets = members.index_by { |wallet| wallet.fetch("id") }

      current.each do |(wallet_id, type), events|
        stream = "#{type}s"
        retained = linked_details(previous.fetch(stream, []), events, wallet_id, primary.fetch("id"))
        payload[stream] = Array(payload[stream]) + retained if retained.any?

        pending = grouped.fetch([ wallet_id, type ], [])
        next if pending.empty?

        key = "#{wallet_id}:#{stream}"
        # Reuse a completed or unsupported check until the candidate evidence
        # changes; never poll every legacy stream on every item sync.
        evidence = pending.map { |event| event.row.slice("id", "created_at", "amount", "native_amount", type) }
        fingerprint = CoinbaseAccount::ActivityHistory.digest(evidence)
        checked = previous.dig("settlement_detail_checks", key)
        if checked&.dig("sha256") != fingerprint
          state = "paginated"
          begin
            rows = coinbase_provider.public_send("get_#{stream}", wallet_id, limit: nil, budget: budget)
            details = linked_details(source_rows(rows, wallets.fetch(wallet_id)), pending, wallet_id, primary.fetch("id"))
            payload[stream] = (Array(payload[stream]) + details).uniq if details.any?
          rescue Provider::Coinbase::ResourceUnavailable
            state = "unavailable"
          end
          checked = { "sha256" => fingerprint, "state" => state }
        end
        (payload["settlement_detail_checks"] ||= {})[key] = checked
      end

      # Reject contradictory explicit links/components before adopting a cache.
      activity_history(retail_payload.merge(payload.slice("buys", "sells")), primary, nil)
    end

    def linked_details(rows, events, wallet_id, primary_id)
      transactions = events.map(&:transaction_id).to_set
      orders = events.filter_map(&:order_id).to_set
      rows.select do |row|
        (row["source_wallet_id"] || primary_id) == wallet_id && row["status"] == "completed" &&
          (transactions.include?(row.dig("transaction", "id")) || orders.include?(row["id"]))
      end
    end

    def activity_history(payload, primary, target)
      CoinbaseAccount::ActivityHistory.new(payload, primary: primary.fetch("id"), asset: currency(primary), currency: target)
    end

    def legacy_preview(wallet, budget)
      transactions = coinbase_provider.get_transactions(wallet.fetch("id"), limit: 100, budget: budget)
      { "transactions" => transactions, "fetched_at" => Time.current.iso8601(6) }
    rescue Provider::Coinbase::ApiError => e
      # The legacy preview is optional; an unrelated wallet may not expose transactions.
      Rails.logger.debug "CoinbaseItem::Importer - Could not fetch optional transaction preview: #{e.message}"
      nil
    end

    def currency(wallet)
      wallet.dig("balance", "currency") || wallet.dig("currency", "code")
    end

    def quantity(wallet)
      value = BigDecimal(wallet.dig("balance", "amount").to_s, exception: false)
      raise IncompleteSnapshot, "Invalid Coinbase wallet balance" unless value&.finite?
      value
    end

    def transaction_time(row)
      Time.iso8601(row["created_at"].to_s)
    rescue ArgumentError
      raise IncompleteSnapshot, "Invalid Coinbase transaction timestamp"
    end
end
