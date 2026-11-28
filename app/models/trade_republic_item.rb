class TradeRepublicItem < ApplicationRecord
  include Syncable, Provided, Unlinking, Encryptable, DestroyableLater

  AccountIdentityMismatch = Class.new(Provider::TradeRepublicClient::Error)
  SupersededAuthentication = Class.new(Provider::TradeRepublicClient::Error)

  # The PIN is accepted only for the authentication request. It is never
  # persisted; session restoration uses the encrypted session blob instead.
  attr_accessor :pin

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  if encryption_ready?
    encrypts :phone_number, deterministic: true
    encrypts :session_blob
    encrypts :pending_login_state
  end

  belongs_to :family
  has_many :trade_republic_accounts, dependent: :destroy

  # QR login does not require the phone number or PIN. The account is created
  # in requires_update state first and receives its authenticated session after
  # the QR challenge is approved in the Trade Republic app.
  validates :phone_number, presence: true, unless: -> { requires_update? || session_configured? }

  scope :active, -> { where(scheduled_for_deletion: false) }
  # Matches ready_for_sync?: a session without a known end (stored before
  # session_expires_at existed) stays syncable until its next save sets one.
  scope :syncable, -> {
    active.where(status: :good, pending_login_state: nil).where.not(session_blob: [ nil, "" ])
      .where("trade_republic_items.session_expires_at IS NULL OR trade_republic_items.session_expires_at > ?", Time.current)
  }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }

  before_save :set_session_expires_at, if: -> { session_blob_changed? || (session_expires_at.nil? && session_configured?) }
  after_commit :schedule_sync_before_session_expires, if: -> { saved_change_to_session_expires_at? && session_expires_at.present? }

  # Reloading represents a new persisted state; never carry an authentication
  # PIN across that boundary in the in-memory model instance.
  def reload(*)
    super.tap { @pin = nil }
  end

  def credentials_configured?
    phone_number.present? || session_configured?
  end

  def session_configured?
    session_blob.present?
  end

  def session_expired?
    session_configured? && session_expires_at.present? && session_expires_at <= Time.current
  end

  def needs_login?
    requires_update? || session_expired?
  end

  def ready_for_sync?
    good? && pending_login_state.blank? && session_configured? && !session_expired?
  end

  # Use the PostgreSQL row version, not cookie/challenge equality or a wall
  # clock. In particular, ctid distinguishes writes in the same transaction.
  # Any item write conservatively invalidates an outstanding provider request.
  def capture_auth_generation
    with_lock { auth_generation }
  end

  def auth_generation
    self.class.uncached { self.class.where(id: id).pick(Arel.sql("xmin::text"), Arel.sql("ctid::text")) }
  end

  def with_auth_generation(expected)
    with_lock do
      next false if scheduled_for_deletion? || auth_generation != expected

      yield
      true
    end
  end

  # Called under the item lock, before either login or import changes state.
  # Lock provider rows too: a setup request may be attaching a local account.
  # A provider row can be the only record of the brokerage identity, even
  # before linking or receiving positions/timeline data. Empty named rows
  # still bind; a row with no recognized identity cannot be safely retargeted.
  def check_brokerage_identity!(account_id)
    mismatch = brokerage_account_id.present? && brokerage_account_id != account_id
    trade_republic_accounts.order(Arel.sql("CASE kind WHEN 'portfolio' THEN 0 WHEN 'crypto' THEN 1 ELSE 2 END"), :id).lock.each do |provider_account|
      allowed_ids = case provider_account.kind
      when "portfolio" then [ account_id ]
      when "cash" then [ "cash:#{account_id}", "CASH-#{account_id}" ]
      when "crypto" then [ "crypto:#{account_id}" ]
      else []
      end
      mismatch ||= !allowed_ids.include?(provider_account.trade_republic_account_id)
    end
    if mismatch
      raise AccountIdentityMismatch, "This connection belongs to a different Trade Republic account. Reconnect the original account or add a new connection."
    end
  end

  # Bind the rendered action to its issuing challenge without exposing the
  # provider's ID or cookies. Mutable poll state is not part of this identity.
  def login_challenge_ref(kind)
    identity = Provider::TradeRepublicClient.login_challenge_identity(pending_login_state)
    return unless identity&.first == kind

    key = Rails.application.key_generator.generate_key("trade-republic-login-challenge-ref")
    OpenSSL::HMAC.hexdigest("SHA256", key, JSON.generate([ id, *identity ]))
  end

  def qr_challenge_ref
    login_challenge_ref(:qr)
  end

  def import_latest_data(generation: capture_auth_generation)
    provider = trade_republic_provider
    raise Provider::TradeRepublicClient::ConfigurationError, "Trade Republic connection is not configured" unless provider

    TradeRepublicItem::Importer.new(self, provider: provider).import(generation: generation)
  rescue => e
    DebugLogEntry.capture(
      category: "sync",
      level: "error",
      message: "TradeRepublicItem #{id} - Failed to import data: #{e.class}",
      source: "trade_republic",
      family: family,
      provider_key: "trade_republic"
    )
    raise
  end

  def process_accounts
    return [] if trade_republic_accounts.empty?

    # Portfolio and Crypto before cash so Saveback trades exist before cash
    # reconciliation removes legacy Saveback withdrawals in the same
    # process_accounts pass, and cash settlements find the trade they link to.
    # Position-routing participants share one transaction and one outcome.
    # Cash must not advance if that transaction failed.
    group_outcomes = {}
    prerequisite_failed = false
    linked_accounts = linked_trade_republic_accounts
      .includes(account_provider: :account)
      .order(Arel.sql("CASE kind WHEN 'portfolio' THEN 0 WHEN 'crypto' THEN 1 WHEN 'cash' THEN 2 ELSE 3 END"), :id)
      .to_a
    cash = linked_accounts.find { |provider| provider.cash? && provider.usable_account }
    linked_accounts.each_with_object([]) do |tr_account, results|
      account = tr_account.current_account
      next unless account
      next if account.pending_deletion? || account.disabled?
      next if tr_account.cash? && prerequisite_failed

      if group_outcomes.key?(tr_account.id)
        results << group_outcomes.fetch(tr_account.id).merge(trade_republic_account_id: tr_account.id)
        next
      end

      group_ids = []
      begin
        processor = TradeRepublicAccount::Processor.new(tr_account)
        group_ids = processor.position_group(include_mixed: true).map(&:id)
        result = if group_ids.any?
          processor.process(cash: cash, expected_position_ids: group_ids)
        else
          processor.process
        end
        Array(result).intersection(group_ids + [ cash&.id ]).each do |id|
          group_outcomes[id] = { success: true, result: result }
        end
        results << { trade_republic_account_id: tr_account.id, success: true, result: result }
      rescue => e
        prerequisite_failed = true unless tr_account.cash?
        group_ids.each { |id| group_outcomes[id] = { success: false, error: e.message } }
        DebugLogEntry.capture(
          category: "sync",
          level: "error",
          message: "TradeRepublicItem #{id} - Failed to process account #{tr_account.id}: #{e.message}",
          source: "trade_republic",
          family: family,
          provider_key: "trade_republic",
          account_provider_id: tr_account.account_provider&.id
        )
        results << { trade_republic_account_id: tr_account.id, success: false, error: e.message }
      end
    end
  end

  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    accounts.reject { |account| account.pending_deletion? || account.disabled? }.each_with_object([]) do |account, results|
      begin
        account.sync_later(
          parent_sync: parent_sync,
          window_start_date: window_start_date,
          window_end_date: window_end_date
        )
        results << { account_id: account.id, success: true }
      rescue => e
        DebugLogEntry.capture(
          category: "sync",
          level: "error",
          message: "TradeRepublicItem #{id} - Failed to schedule sync for account #{account.id}: #{e.message}",
          source: "trade_republic",
          family: family,
          provider_key: "trade_republic",
          account_id: account.id
        )
        results << { account_id: account.id, success: false, error: e.message }
      end
    end
  end

  def accounts
    trade_republic_accounts.includes(account_provider: :account).filter_map(&:current_account).uniq
  end

  def linked_trade_republic_accounts
    trade_republic_accounts.joins(:account_provider)
  end

  def linked_accounts_count
    trade_republic_accounts.joins(:account_provider).count
  end

  def unlinked_accounts_count
    trade_republic_accounts.left_joins(:account_provider).where(account_providers: { id: nil }).count
  end

  def total_accounts_count
    trade_republic_accounts.count
  end

  def has_completed_initial_setup?
    accounts.any?
  end

  def sync_status_summary
    total = total_accounts_count
    linked = linked_accounts_count
    unlinked = unlinked_accounts_count

    if total.zero?
      I18n.t("trade_republic_items.sync_status.no_accounts")
    elsif unlinked.zero?
      I18n.t("trade_republic_items.sync_status.all_linked", count: linked)
    else
      I18n.t("trade_republic_items.sync_status.partial", linked: linked, unlinked: unlinked)
    end
  end

  def institution_display_name
    I18n.t("trade_republic_items.defaults.name")
  end

  def sync_history(limit: 5)
    syncs.ordered.limit(limit)
  end

  def data_quality_summary
    positions = trade_republic_accounts.where(kind: "portfolio").flat_map { |account| Array(account.raw_positions_payload) }
    portfolio_events = trade_republic_accounts.where(kind: "portfolio").flat_map { |account| Array(account.raw_timeline_payload) }
    cash_events = trade_republic_accounts.where(kind: "cash").flat_map { |account| Array(account.raw_timeline_payload) }
    unique_events = TradeRepublicAccount::DataHelpers.unique_timeline_events(portfolio_events, cash_events)
    hash_positions = positions.select { |position| position.is_a?(Hash) }
    unknown_events = unique_events.count do |event|
      Provider::TradeRepublicTimelineEvent.classify(event) == :unknown
    end
    pending_trade_details = unique_events.count do |event|
      Provider::TradeRepublicClient.incomplete_trade_detail_event?(event)
    end

    {
      positions: hash_positions.size,
      unpriced_positions: hash_positions.count { |position| position["price"].blank? },
      events: unique_events.size,
      unknown_events: unknown_events,
      pending_trade_details: pending_trade_details,
      linked_accounts: linked_accounts_count,
      unlinked_accounts: unlinked_accounts_count
    }
  end

  def reconciliation_summary
    trade_republic_accounts.filter_map do |provider_account|
      account = provider_account.current_account
      next if account.blank?

      expected = provider_account.account_balance.to_d
      actual = account.balance.to_d
      difference = (expected - actual).abs
      {
        kind: provider_account.kind,
        account_id: account.id,
        expected: expected,
        actual: actual,
        difference: difference,
        reconciled: difference < BigDecimal("0.01")
      }
    end
  end

  def expense_summary(days: 30)
    entries = accounts.flat_map do |account|
      account.entries.where(source: "trade_republic", entryable_type: "Transaction")
        .where(date: days.days.ago.to_date..Date.current)
    end
    expenses = entries.select { |entry| entry.amount.to_d.positive? }

    {
      count: expenses.size,
      total: expenses.sum { |entry| entry.amount.to_d },
      days: days
    }
  end

  private

    def set_session_expires_at
      self.session_expires_at = session_configured? ? Provider::TradeRepublicSession.expires_at(session_blob) : nil
    end

    def schedule_sync_before_session_expires
      TradeRepublicPreExpirySyncJob.schedule_for(self)
    end
end
