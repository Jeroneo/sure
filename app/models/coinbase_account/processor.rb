# Materialize a single Coinbase wallet snapshot under the account lock.
class CoinbaseAccount::Processor
  attr_reader :coinbase_account

  def initialize(coinbase_account)
    @coinbase_account = coinbase_account
  end

  # Supplying the exact latest holding ID replays activity and basis without
  # changing valuation, quantity, security, or the account's cash/balance.
  # manual_basis_anchor must be the exact reviewed preview, not a boolean.
  def process(manual_basis_override: nil, current_holding_id: nil, manual_basis_anchor: nil)
    process_snapshot(current_holding_id:, manual_basis_override:, manual_basis_anchor:)
  end

  # Read-only, with no fetches. Inspect the cutoff, existing basis, quantity,
  # currency, evidence digest and any precision residual before opting in.
  def preview_manual_basis_anchor(current_holding_id:)
    raise CoinbaseAccount::BasisProjector::ManualBasisConflict, "Coinbase anchor requires the explicit current holding ID" if current_holding_id.blank?
    process_snapshot(current_holding_id:, preview: true)
  end

  # Called only with the item's captured account/link locks held. No remote I/O.
  def publish_prepared!(account, route, mark, current_holding_id: nil, manual_basis_override: nil, manual_basis_anchor: nil, preview: false)
    activate = !manual_basis_anchor.nil?
    holdings = CoinbaseAccount::HoldingsProcessor.new(coinbase_account, account: account, link_id: route.link_id, mark: mark, locked: true)
    unless governed_asset?
      if current_holding_id || manual_basis_override || activate || preview
        raise CoinbaseAccount::ActivityWriter::Conflict, "Coinbase replay requires an unambiguous linked BTC, ETH, or SOL account"
      end
      return publish_ordinary!(account, holdings)
    end

    provider = AccountProvider.find(route.link_id)
    holding = holdings.existing_current!(current_holding_id) if current_holding_id
    currency = holding&.currency || holdings.native_currency
    payload = coinbase_account.raw_transactions_payload || {}
    anchor_key = CoinbaseAccount::BasisProjector::ANCHOR_KEY
    if payload.key?(anchor_key)
      anchor = payload[anchor_key]
      if preview || activate || manual_basis_override
        raise CoinbaseAccount::BasisProjector::ManualBasisConflict, "A Coinbase manual opening anchor is already active"
      end
      origin = verify_anchor_origin!(account, provider, anchor)
    end

    history = CoinbaseAccount::ActivityHistory.new(payload, primary: coinbase_account.account_id, asset: coinbase_account.currency, currency: currency)
    if anchor
      # Dependency discovery is read-only and authenticates the active prefix.
      # A pre-cutoff revision belongs to the manual basis conflict, even if
      # the same input would also fail accepted activity reconciliation.
      CoinbaseAccount::BasisProjector.new(history, quantity: coinbase_account.current_balance, currency: currency)
        .settlement_fx_dependencies(opening: anchor.fetch("opening"))
    end
    unless preview
      writer = CoinbaseAccount::ActivityWriter.new(account: account, wallet: coinbase_account.account_id, asset: coinbase_account.currency)
      writer.reconcile(history.events, completed_transaction_identities: history.completed_transaction_identities)
    end
    holding = holdings.process unless current_holding_id
    if holding && (holding.account_provider_id != provider.id || holding.qty != coinbase_account.current_balance || holding.currency != currency)
      raise CoinbaseAccount::ActivityWriter::Conflict, "Coinbase current holding ownership, quantity, or currency mismatch"
    end
    holding&.lock!
    projector = CoinbaseAccount::BasisProjector.new(history, quantity: coinbase_account.current_balance,
      currency: currency, current_price: -> { precision_price(holding) })

    if preview || activate
      proposal = projector.opening_proposal(holding, asset: coinbase_account.currency)
      return proposal if preview
      unless proposal == manual_basis_anchor
        raise CoinbaseAccount::BasisProjector::ManualBasisConflict, "Coinbase anchor inputs changed since review"
      end
      anchor = { "opening" => proposal, "opening_sha256" => CoinbaseAccount::ActivityHistory.digest(proposal),
        "origin_quantity" => proposal.fetch("quantity"), "activated_at" => Time.current.utc.iso8601(6) }
    end

    if anchor && (!holding || projector.holding_identity(holding).values_at("security_id", "currency") !=
        anchor.fetch("opening").fetch("holding").values_at("security_id", "currency"))
      raise CoinbaseAccount::BasisProjector::ManualBasisConflict, "Coinbase anchor current holding binding changed"
    end
    if origin && origin.id == holding.id && projector.holding_identity(origin) != projector.holding_identity(holding)
      raise CoinbaseAccount::BasisProjector::ManualBasisConflict, "Coinbase anchor origin identity changed during materialization"
    end
    result = projector.project(opening: anchor&.fetch("opening"))
    if anchor && !result.basis && result.reason != "no_open_position"
      raise CoinbaseAccount::BasisProjector::ManualBasisConflict, "Coinbase anchor cannot publish basis: #{result.reason}"
    end

    if writer && history.events.any?
      writer.process(security: holding&.security || holdings.effective_security, provider_security: holdings.provider_security)
    end
    if (result.basis || anchor) && (writer&.protected_count.to_i.positive? || account.entries.where(entryable_type: "Trade").where.not(id: writer&.entry_ids || []).exists?)
      if anchor
        raise CoinbaseAccount::BasisProjector::ManualBasisConflict, "Coinbase anchor cannot use additional or protected native trades"
      end
      result.basis = nil
      result.reason = "additional_or_protected_native_trades"
    end

    if anchor && !activate && (holding.cost_basis_locked? || holding.cost_basis_source == "manual")
      result.basis = nil
      result.reason = "user_locked_basis"
    else
      projector.publish!(holding, result, manual_override: manual_basis_override, opening_activation: activate)
    end
    if activate || (origin && origin.id == holding.id && anchor.fetch("origin_quantity") != holding.qty.to_s("F"))
      anchor = anchor.merge("origin_quantity" => holding.qty.to_s("F"))
      coinbase_account.update!(raw_transactions_payload: payload.merge(anchor_key => anchor))
    end
    report_basis_evidence(account, provider, result, activation: activate ? proposal : nil)

    unless current_holding_id
      native_value = holding&.amount || mark.amount
      account.update!(balance: native_value, cash_balance: 0, currency: holdings.native_currency)
    end
    result
  end

  private
    def process_snapshot(current_holding_id:, manual_basis_override: nil, manual_basis_anchor: nil, preview: false)
      explicit = current_holding_id || manual_basis_override || manual_basis_anchor || preview
      if manual_basis_anchor && (current_holding_id.blank? || manual_basis_override)
        raise CoinbaseAccount::BasisProjector::ManualBasisConflict, "Coinbase anchor requires an explicit current holding and no replacement override"
      end
      item = coinbase_account.coinbase_item
      routes = CoinbaseAccount.publication_routes(item)
      route = routes.find { |candidate| candidate.wallet_id == coinbase_account.id }
      unless route&.eligible?(item.family_id) && (!explicit || CoinbaseItem::Importer::HISTORY_CURRENCIES.include?(route.asset))
        raise CoinbaseAccount::ActivityWriter::Conflict, "Coinbase replay requires an unambiguous linked BTC, ETH, or SOL account" if explicit
        return
      end

      source = coinbase_account.reload
      baseline = snapshot_identity(source)
      validate_admitted_history!(item.coinbase_accounts.to_a, routes, item.family_id) if governed_asset?
      unless current_holding_id
        mark = CoinbaseAccount::HoldingsProcessor.new(source, account: Account.find(route.account_id), link_id: route.link_id)
          .prepare_mark(-> { item.coinbase_provider }, governed: governed_asset?)
      end
      item.with_lock(requires_new: true) do
        wallets, accounts = CoinbaseAccount.lock_publication_routes!(item, routes)
        locked_wallet = wallets.fetch(route.wallet_id)
        unless snapshot_identity(locked_wallet) == baseline
          raise CoinbaseAccount::ActivityWriter::Conflict, "Coinbase snapshot changed while preparing publication; refresh again"
        end
        validate_admitted_history!(wallets.values, routes, item.family_id) if governed_asset?
        self.class.new(locked_wallet).publish_prepared!(accounts.fetch(route.account_id), route, mark,
          current_holding_id: current_holding_id, manual_basis_override: manual_basis_override, manual_basis_anchor: manual_basis_anchor, preview: preview)
      end
    rescue StandardError => error
      DebugLogEntry.capture(category: "provider_sync_error", level: "error", source: self.class.name,
        provider_key: "coinbase", account_provider: coinbase_account.account_provider,
        message: error.message, metadata: { error_class: error.class.name })
      raise
    end

    def governed_asset?
      CoinbaseItem::Importer::HISTORY_CURRENCIES.include?(coinbase_account.currency)
    end

    def validate_admitted_history!(wallets, routes, family_id)
      pins = CoinbaseItem::Importer.require_admitted_history!(wallets, routes, family_id: family_id)
      unless pins.key?(coinbase_account.account_id)
        raise CoinbaseItem::Importer::IncompleteSnapshot, "Coinbase financial publication requires an admitted six-source roster"
      end
    end

    def snapshot_identity(wallet)
      wallet.attributes.slice("id", "coinbase_item_id", "account_id", "currency", "current_balance", "raw_payload", "raw_transactions_payload")
    end

    # Preserve the ordinary buy/sell ledger for other exclusively linked crypto.
    # Do not feed these rows into the cashless writer or basis projector.
    def publish_ordinary!(account, holdings)
      holding = holdings.process
      payload = coinbase_account.raw_transactions_payload || {}
      [ [ "transactions", nil ], [ "buys", "buy" ], [ "sells", "sell" ] ].each do |stream, legacy_type|
        Array(payload[stream]).each { |row| publish_ordinary_trade!(account, holdings, row, legacy_type) }
      end
      account.update!(balance: holding&.amount || 0, cash_balance: 0, currency: holdings.native_currency)
      true
    end

    def publish_ordinary_trade!(account, holdings, row, legacy_type)
      type = legacy_type || row["type"]
      return unless row["status"] == "completed" && %w[buy sell].include?(type) && row.dig("amount", "currency") == coinbase_account.currency
      return unless row["id"].is_a?(String) && row["id"].match?(CoinbaseAccount::ActivityHistory::IDENTITY_PATTERN)

      source_id = "coinbase_#{legacy_type || 'txn'}_#{row.fetch('id')}"
      label = type == "buy" ? "Buy" : "Sell"
      if (entry = account.entries.find_by(external_id: source_id))
        if entry.source == "coinbase" && entry.trade? && !entry.protected_from_sync? && !entry.reconciled? && entry.entryable.investment_activity_label.blank?
          entry.entryable.update!(investment_activity_label: label) unless entry.entryable.locked_attributes.present?
        end
        return
      end

      qty = row.dig("amount", "amount").to_d.abs
      date = Time.zone.parse(row["created_at"]).to_date
      return if qty.zero?

      total = legacy_type ? row["total"] : row["native_amount"]
      amount = total&.fetch("amount", nil).to_d.abs
      currency = total&.fetch("currency", nil) || holdings.native_currency
      if legacy_type
        price = row.dig("unit_price", "amount").to_d
      else
        subtotal = row.dig(type, "subtotal", "amount").to_d
        amount = subtotal if subtotal.positive?
        price = (amount / qty).round(8)
      end
      security = holdings.effective_security
      account.entries.create!(date: date, name: "#{label} #{security.ticker}", amount: type == "buy" ? -amount : amount,
        currency: currency, external_id: source_id, source: "coinbase", notes: row["description"],
        entryable: Trade.new(security: security, qty: type == "buy" ? qty : -qty, price: price, currency: currency, investment_activity_label: label))
    end

    def verify_anchor_origin!(account, provider, anchor)
      opening = anchor["opening"] if anchor.is_a?(Hash)
      unless opening.is_a?(Hash) && anchor["opening_sha256"] == CoinbaseAccount::ActivityHistory.digest(opening) &&
          opening["asset"] == coinbase_account.currency
        raise CoinbaseAccount::BasisProjector::ManualBasisConflict, "Invalid Coinbase anchor metadata"
      end
      expected = opening.fetch("holding").except("cost_basis", "cost_basis_source", "cost_basis_locked", "updated_at")
      origin = account.holdings.where(account_provider_id: provider.id).lock.find_by(id: expected.fetch("id"))
      actual = origin&.attributes&.slice(*expected.keys)&.merge("date" => origin.date.iso8601)
      unless actual == expected && origin.qty.to_s("F") == anchor.fetch("origin_quantity")
        raise CoinbaseAccount::BasisProjector::ManualBasisConflict, "Coinbase anchor holding identity or quantity changed"
      end
      origin
    end

    def precision_price(holding)
      return unless holding
      return holding.price if holding.price.positive?
      return unless holding.qty.zero?

      # The closed holding has an intentional zero mark. A remaining residual
      # still needs a genuine quote, never a zero monetary bound by default.
      holding.security.prices.find_by(date: Date.current, currency: holding.currency, provisional: false)&.price
    end


    def report_basis_evidence(account, provider, result, activation:)
      return unless activation || result.precision_residual
      DebugLogEntry.log!(category: "provider_sync", level: "info", source: self.class.name, provider_key: "coinbase",
        message: activation ? "Activated a manual Coinbase opening basis for forward projection only" : "Coinbase bounded quantity residual (cause unknown)",
        account: account, account_provider: provider, metadata: { precision_residual: result.precision_residual,
          basis_origin: result.basis_origin, cutoff: activation&.fetch("cutoff"), holding_id: activation&.dig("holding", "id") }.compact)
    end
end
