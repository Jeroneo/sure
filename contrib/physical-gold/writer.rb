# Loaded by a Rails runner; not part of the upstream image or its boot path.
require "json"
require "time"
require "bigdecimal"

class SureGoldWriter
  MARKER = ENV.fetch("SURE_GOLD_MARKER").freeze
  LOCK_NAME = ENV.fetch("SURE_GOLD_LOCK_NAME").freeze
  SOURCE = "https://api.gold-api.com/price/XAU/EUR".freeze
  NAME = ENV.fetch("SURE_GOLD_NAME").freeze
  PURCHASE_DATE = Date.iso8601(ENV.fetch("SURE_GOLD_PURCHASE_DATE"))
  COST = BigDecimal(ENV.fetch("SURE_GOLD_COST"))
  NOTES = "#{MARKER}\nManaged physical gold: 0.25 fine troy ounce. Daily EUR spot valuation excludes premiums and selling fees; purchase cost remains in the opening anchor. No historical prices are backfilled.".freeze

  def self.owner!(family_id, owner_id)
    user = User.find(owner_id)
    raise "Wrong or inactive owner" unless user.family_id == family_id && user.active?
    user
  end

  def self.lock!
    ActiveRecord::Base.connection.execute("SELECT pg_advisory_xact_lock(hashtext(#{ActiveRecord::Base.connection.quote(LOCK_NAME)}))")
  end

  def self.bootstrap(family_id:, owner_id:)
    owner = owner!(family_id, owner_id)
    Account.transaction do
      lock!
      family = Family.find(family_id)
      matches = family.accounts.where("notes LIKE ?", "%#{MARKER}%").to_a
      raise "Duplicate integration identity" if matches.size > 1
      account = matches.first
      unless account
        raise "A similarly named account already exists" if family.accounts.where(name: NAME).exists?
        account = family.accounts.create_and_sync(
          { name: NAME, balance: COST, currency: "EUR", owner: owner,
            accountable_type: "Investment", accountable_attributes: { subtype: "gold" }, notes: NOTES },
          skip_initial_sync: true, opening_balance_date: PURCHASE_DATE
        )
        account.lock_saved_attributes!
      end
      verify_account!(account, family_id, owner_id)
      { "account_id" => account.id, "family_id" => family_id, "owner_id" => owner_id }
    end
  end

  def self.verify_account!(account, family_id, owner_id)
    raise "Wrong account ownership" unless account.family_id == family_id && account.owner_id == owner_id
    raise "Account is not the managed manual gold asset" unless account.active? && account.investment? && account.accountable.subtype == "gold" && account.currency == "EUR" && account.notes.to_s.include?(MARKER) && !account.linked?
    raise "Managed account contains trades or holdings" if account.trades.exists? || account.holdings.exists?
    raise "Original purchase cost/date changed" unless account.opening_anchor_date == PURCHASE_DATE && account.opening_anchor_balance == COST
  end

  def self.validate_quote!(payload)
    raise "Wrong source/quantity/currency" unless payload["marker"] == MARKER && payload["source"] == SOURCE && payload["currency"] == "EUR" && payload["fine_troy_ounces"] == "0.25"
    raise "Missing source digest" unless payload["source_sha256"].to_s.match?(/\A[0-9a-f]{64}\z/)
    rate = BigDecimal(payload.fetch("price_eur_per_oz"))
    amount = BigDecimal(payload.fetch("amount"))
    raise "Invalid quote rate/amount" unless rate.finite? && amount.finite? && rate >= 100 && rate <= 100_000 && amount == (rate * BigDecimal("0.25")).round(2, BigDecimal::ROUND_HALF_UP)
    stamp = payload.fetch("quote_updated_at")
    raise "Quote timestamp must be UTC" unless stamp.end_with?("Z")
    observed = Time.iso8601(stamp)
    age = Time.now.utc - observed
    raise "Stale or future quote" unless age.between?(-300, 96 * 3600)
    date = Date.iso8601(payload.fetch("date"))
    raise "Quote date mismatch" unless date == observed.utc.to_date && date > PURCHASE_DATE
    [ date, rate, amount ]
  end

  def self.wait_for_sync!(sync_id, timeout: 90)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    sync = Sync.find(sync_id)
    loop do
      sync.reload
      raise "Account synchronization failed" if sync.status == "failed"
      break if sync.status == "completed"
      raise "Account synchronization timed out" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 2
    end
  end

  def self.apply(payload)
    date, rate, amount = validate_quote!(payload)
    owner!(payload.fetch("family_id"), payload.fetch("owner_id"))
    Account.transaction do
      lock!
      account = Account.lock.find(payload.fetch("account_id"))
      verify_account!(account, payload.fetch("family_id"), payload.fetch("owner_id"))
      managed = account.entries.valuations.where("notes LIKE ?", "%#{MARKER}%")
      raise "Out-of-order quote date" if managed.maximum(:date)&.>(date)
      entries = account.entries.valuations.where(date: date).to_a
      raise "Multiple valuations on quote date" if entries.size > 1
      existing = entries.first
      previous = nil
      if existing
        previous = JSON.parse(existing.notes.to_s)
        raise "Refusing to overwrite an unowned/manual valuation" unless previous["marker"] == MARKER && existing.entryable.reconciliation?
        raise "Managed valuation manually changed" unless existing.amount == BigDecimal(previous.fetch("amount"))
        raise "Out-of-order quote timestamp" if Time.iso8601(payload.fetch("quote_updated_at")) < Time.iso8601(previous.fetch("quote_updated_at"))
      end
      changed = !previous || existing.amount != amount || BigDecimal(previous.fetch("price_eur_per_oz")) != rate
      if changed
        result = if existing
          account.update_reconciliation(existing, balance: amount, date: date)
        else
          account.create_reconciliation(balance: amount, date: date)
        end
        raise result.error_message unless result.success?
        entry = account.entries.valuations.find_by!(date: date)
        entry.update!(name: "Gold spot valuation — 1/4 oz", notes: payload.except("owner_id", "family_id").to_json)
        entry.lock_saved_attributes!
      end
      sync = account.syncs.order(created_at: :desc).first
      sync = account.sync_later if sync.nil? || sync.status == "failed"
      { "status" => changed ? "updated" : "unchanged", "account_id" => account.id,
        "date" => date.iso8601, "amount_eur" => amount.to_s("F"),
        "valuation_count_for_date" => account.entries.valuations.where(date: date).count,
        "sync_id" => sync&.id }
    end
  end
end
