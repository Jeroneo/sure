# Current native holding basis, not an attribution of historical tax gains.
class CoinbaseAccount::BasisProjector
  ANCHOR_KEY = "manual_basis_anchor_v1".freeze
  ANCHOR_ORIGIN = "manual_opening_basis_forward_only".freeze
  MAX_PRECISION_RESIDUAL = BigDecimal("0.0000001")
  CENT = BigDecimal("0.01")
  OPENING_REASONS = %w[unknown_original_transfer_cost unclassified_incoming_activity missing_positive_native_value].freeze
  Result = Struct.new(:basis, :reason, :residual, :wallet_residuals, :precision_residual, :basis_origin, keyword_init: true)
  class ManualBasisConflict < StandardError; end
  class MissingSettlementFx < ManualBasisConflict
    def initialize(from, to, date)
      super("Coinbase missing exact historical settlement FX #{from}/#{to} on #{date}")
    end
  end

  # Only replay-derived averages can be known zero. An absent average stays
  # unknown; a reward's reference price never supplies invested principal.
  def self.economic_basis(average)
    average.round(4) if average&.finite? && !average.negative?
  end

  def self.manual_opening_cost(opening)
    cost = BigDecimal(opening.dig("holding", "cost_basis").to_s, exception: false)
    cost if cost&.finite? && cost.positive?
  end

  def initialize(history, quantity:, currency:, current_price: nil)
    @history, @quantity, @currency, @current_price = history, quantity, currency, current_price
  end

  # Read-only proposal; the processor recomputes it under the same locks when
  # applying. The caller must consent to this exact existing manual value and
  # snapshot, not just request replacement of an unspecified manual basis.
  def opening_proposal(holding, asset:)
    result = project
    cutoff = parse_cutoff(@history.fetched_at)
    unless %w[ETH SOL].include?(asset) && holding&.persisted? && holding.qty == @quantity && holding.currency == @currency &&
        holding.date == cutoff.getutc.to_date &&
        holding.cost_basis_source == "manual" && holding.cost_basis_locked? && holding.cost_basis&.finite? && holding.cost_basis.positive? &&
        OPENING_REASONS.include?(result.reason) && @history.events.none? { |event| event.time > cutoff }
      raise ManualBasisConflict, "Coinbase anchor requires a dated, reconciled snapshot with a locked manual basis and unavailable full replay"
    end

    {
      "kind" => ANCHOR_ORIGIN, "asset" => asset, "currency" => @currency, "quantity" => @quantity.to_s("F"),
      "cutoff" => cutoff.utc.iso8601(9), "source_wallets" => wallet_currencies,
      "source_events" => @history.anchor_evidence(cutoff),
      "opening_wallet_balances" => @history.wallets.transform_values { |(_, balance)| balance.to_s("F") },
      "unavailable_full_replay_reason" => result.reason, "precision_residual" => result.precision_residual,
      "holding" => holding_identity(holding).merge("cost_basis" => holding.cost_basis.to_s("F"),
        "cost_basis_source" => holding.cost_basis_source, "cost_basis_locked" => holding.cost_basis_locked?,
        "updated_at" => holding.updated_at.utc.iso8601(6))
    }
  end

  def holding_identity(holding)
    holding.attributes.slice("id", "account_id", "account_provider_id", "security_id", "provider_security_id", "external_id", "currency")
      .merge("date" => holding.date.iso8601)
  end

  # Discover from normalized source evidence, before any ledger exists for
  # these rows. The locked projector independently binds the required proof.
  def settlement_fx_dependencies(opening: nil)
    return fx_dependencies(forward_events(verify_opening!(opening)), forward_only: true) if opening
    return [] unless @history.complete? && @quantity.positive?

    fx_dependencies(open_position_events(forward_events(nil)))
  end

  def project(opening: nil)
    cutoff = verify_opening!(opening) if opening
    return Result.new(reason: "incomplete_history") unless @history.complete?

    events = @history.events
    quantities = events.group_by(&:wallet_id).transform_values { |rows| rows.sum(&:qty) }
    wallet_residuals = @history.wallets.to_h do |wallet_id, (_code, balance)|
      [ wallet_id, quantities.fetch(wallet_id, 0.to_d) - balance ]
    end
    residual = events.sum(&:qty) - @quantity
    result = Result.new(residual: residual, wallet_residuals: wallet_residuals, basis_origin: opening && ANCHOR_ORIGIN)
    unless @history.wallets.values.sum(&:last) == @quantity && reconcile_precision(result)
      return result.tap { |r| r.reason = "quantity_mismatch" }
    end
    if events.any? { |event| event.time > Time.current }
      return result.tap { |r| r.reason = "future_source_activity" }
    end
    if opening && !reconcile_forward_precision(result, opening, cutoff)
      return result.tap { |r| r.reason = "post_anchor_quantity_mismatch" }
    end

    effective_events = forward_events(cutoff)
    if effective_events.any? { |event| event.type == "unstaking_transfer" }
      return result.tap { |r| r.reason = "unpaired_internal_movement" }
    end
    # UUID order cannot decide whether an unrelated acquisition occurs before a same-time sale.
    if effective_events.group_by(&:time).values.any? { |group| group.any? { |event| event.qty.positive? } && group.any? { |event| event.qty.negative? } }
      return result.tap { |r| r.reason = "ambiguous_source_order" }
    end

    settlement_rates = verified_settlement_rates(opening ? fx_dependencies(effective_events, forward_only: true) :
      fx_dependencies(open_position_events(effective_events)))
    tracker = Holding::CostBasisTracker.new
    qty = opening ? BigDecimal(opening.fetch("quantity")) : 0.to_d
    tracker.buy(BigDecimal(opening.fetch("holding").fetch("cost_basis")), qty) if opening
    unknown = nil
    effective_events.each do |event|
      if opening && (reason = unsupported_forward_event(event))
        return result.tap { |r| r.reason = reason }
      end
      qty += event.qty
      return result.tap { |r| r.reason = "negative_intermediate_quantity" } if qty.negative?
      if event.qty.positive?
        cost = converted_cost(event, settlement_rates)
        reason = event.basis_reason || "missing_acquisition_fx" unless cost
        return result.tap { |r| r.reason = reason } if opening && !cost
        unknown ||= reason if !cost && !event.economic_acquisition_cost
        tracker.buy(cost && cost / event.qty, event.qty)
      else
        tracker.sell(event.qty)
        unknown = nil if qty.zero?
      end
    end
    if opening && (qty.zero? != @quantity.zero?)
      return result.tap { |r| r.reason = "unverified_position_close" }
    end
    return result.tap { |r| r.reason = "no_open_position" } unless @quantity.positive?

    result.basis = self.class.economic_basis(tracker.average_cost) unless unknown
    result.reason = unknown || "no_verified_basis" unless result.basis
    result
  end

  # Overrides are opt-in compare-and-set operations for the one current row.
  # Routine syncs never pass an override; later user-entered locks are respected.
  def publish!(holding, result, manual_override: nil, opening_activation: false)
    if opening_activation
      # First publication retains the manual value exactly; change only the
      # source/lock so sync can take over. No inferred historical replacement.
      holding.update!(cost_basis_source: "calculated", cost_basis_locked: false)
    elsif manual_override
      unless holding&.persisted? && holding.id == manual_override.fetch(:holding_id) &&
          holding.cost_basis_source == "manual" && holding.cost_basis_locked? &&
          holding.cost_basis == BigDecimal(manual_override.fetch(:expected_basis).to_s) && result.basis
        raise ManualBasisConflict, "Coinbase manual basis changed or no verified replacement is available"
      end
      DebugLogEntry.log!(category: "provider_sync", level: "info", source: self.class.name, provider_key: "coinbase",
        message: "Explicitly replaced current locked manual Coinbase basis", account: holding.account,
        account_provider: holding.account_provider, metadata: { holding_id: holding.id, currency: holding.currency,
          previous_basis: holding.cost_basis.to_s("F"), replacement_basis: result.basis.to_s("F") })
      holding.update!(cost_basis: result.basis, cost_basis_source: "calculated", cost_basis_locked: false)
    elsif holding && !holding.cost_basis_locked?
      if result.basis && holding.cost_basis_replaceable_by?("calculated")
        holding.assign_attributes(cost_basis: result.basis, cost_basis_source: "calculated")
      elsif !result.basis && holding.cost_basis_source == "calculated"
        holding.assign_attributes(cost_basis: nil, cost_basis_source: nil)
      end
      holding.save! if holding.changed?
    end
    result
  end

  private
    def parse_cutoff(value)
      time = Time.iso8601(value.to_s)
      raise ManualBasisConflict, "Coinbase anchor cutoff is in the future" if time > Time.current
      time
    rescue ArgumentError
      raise ManualBasisConflict, "Coinbase anchor requires an explicit timestamp from the source snapshot"
    end

    def wallet_currencies
      @history.wallets.transform_values(&:first)
    end

    def verify_opening!(opening)
      cutoff = parse_cutoff(opening.fetch("cutoff"))
      unless @history.complete? && opening.fetch("kind") == ANCHOR_ORIGIN && opening.fetch("currency") == @currency &&
          opening.fetch("source_wallets") == wallet_currencies && opening.fetch("source_events") == @history.anchor_evidence(cutoff)
        raise ManualBasisConflict, "Coinbase anchor source evidence changed (backdated, missing, revised, or reclassified activity)"
      end
      unless self.class.manual_opening_cost(opening)
        raise ManualBasisConflict, "Coinbase anchor requires a finite positive manual opening basis"
      end
      cutoff
    end

    def reconcile_precision(result)
      return true if result.residual.zero? && result.wallet_residuals.values.all?(&:zero?)

      result.precision_residual = bounded_precision_evidence(result.residual, result.wallet_residuals)
    end

    def bounded_precision_evidence(residual, wallet_residuals)
      absolute = wallet_residuals.values.map(&:abs)
      return unless residual.abs <= MAX_PRECISION_RESIDUAL && absolute.all? { |diff| diff <= MAX_PRECISION_RESIDUAL }
      price = @current_price.respond_to?(:call) ? @current_price.call : @current_price
      return unless price&.finite? && price.positive?
      # Absolute per-wallet sum avoids hiding offsets. This is an unexplained
      # source-vs-observed residual; no synthetic activity or known cause.
      impact = [ absolute.sum, residual.abs ].max * price
      return unless impact < CENT

      precision_quantities(residual, wallet_residuals).merge(
        "unit_price" => price.to_s("F"), "currency" => @currency, "absolute_value_bound" => impact.to_s("F"))
    end

    def precision_quantities(residual, wallet_residuals)
      { "quantity" => residual.to_s("F"), "wallet_quantities" => wallet_residuals.transform_values { |diff| diff.to_s("F") } }
    end

    def reconcile_forward_precision(result, opening, cutoff)
      changes = @history.events.select { |event| event.time > cutoff }.group_by(&:wallet_id).transform_values { |rows| rows.sum(&:qty) }
      opening_balances = opening.fetch("opening_wallet_balances")
      residuals = @history.wallets.to_h do |wallet, (_code, balance)|
        [ wallet, BigDecimal(opening_balances.fetch(wallet)) + changes.fetch(wallet, 0) - balance ]
      end
      return true if residuals.values.all?(&:zero?)

      # Bound the forward discrepancy independently of the full-history
      # residual, which includes any discrepancy already present at opening.
      forward = bounded_precision_evidence(residuals.values.sum, residuals)
      return false unless forward

      result.precision_residual ||= precision_quantities(result.residual, result.wallet_residuals)
      result.precision_residual["forward"] = forward
      true
    end

    def unsupported_forward_event(event)
      return "unpaired_internal_movement" if CoinbaseAccount::ActivityHistory::INTERNAL_TYPES.include?(event.type)
      if %w[buy sell advanced_trade_fill].include?(event.type)
        return "unverified_post_anchor_settlement" unless event.verified_settlement
      elsif !event.reward?
        return event.basis_reason || "unsupported_post_anchor_activity"
      end
      nil
    end

    def forward_events(cutoff)
      @history.events.reject { |event| event.pair || event.qty.zero? || (cutoff && event.time <= cutoff) }
    end

    # Unknown acquisition cost makes the entire open average unavailable.
    # Neither a closed lot nor a history that needs an opening anchor should
    # force a cold FX lookup for an average we cannot publish.
    def open_position_events(events)
      qty = 0.to_d
      start = 0
      events.each_with_index do |event, index|
        qty += event.qty
        return [] if qty.negative? || event.time > Time.current
        start = index + 1 if qty.zero?
      end
      open = events.drop(start)
      open.any? { |event| event.qty.positive? && event.economic_acquisition_cost.nil? } ? [] : open
    end

    def fx_dependencies(events, forward_only: false)
      now = Time.current
      events.filter_map do |event|
        next if event.time > now || event.currency == @currency || event.reward?
        required = if forward_only
          !unsupported_forward_event(event) && (event.verified_settlement || event.acquisition_cost)
        else
          event.qty.positive? && event.acquisition_cost
        end
        [ event.currency, @currency, event.date ] if required
      end.uniq
    end

    def verified_settlement_rates(dependencies)
      return {} if dependencies.empty?

      evidence = @history.settlement_fx_evidence
      proofs = evidence.is_a?(Array) ? evidence.grep(Hash).group_by { |proof| proof.values_at("from_currency", "to_currency", "date") } : {}
      dependencies.to_h do |from, to, date|
        matches = proofs.fetch([ from, to, date.iso8601 ], [])
        rate = matches.one? ? exact_proof_rate(matches.first) : nil
        raise MissingSettlementFx.new(from, to, date) unless rate
        [ [ from, to, date ], rate ]
      end
    end

    def exact_proof_rate(proof)
      return unless proof["source"] == CoinbaseItem::FxImporter::EVIDENCE_SOURCE

      value = proof["rate"]
      return unless value.is_a?(String) && value.match?(/\A\d+(?:\.\d+)?\z/)

      rate = BigDecimal(value, exception: false)
      rate if rate&.finite? && rate.positive?
    end

    def converted_cost(event, settlement_rates)
      cost = event.economic_acquisition_cost
      return cost if cost.nil? || cost.zero? || event.currency == @currency

      rate = settlement_rates[[ event.currency, @currency, event.date ]]
      cost * rate if rate
    end
end
