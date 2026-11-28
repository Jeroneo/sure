class AccountProvider < ApplicationRecord
  DETACHED_TRADE_REPUBLIC_HOLDING_IDS = "detached_trade_republic_holding_ids".freeze
  DETACHED_TRADE_REPUBLIC_MANUAL_IDS = "detached_trade_republic_manual_ids".freeze

  belongs_to :account
  belongs_to :provider, polymorphic: true

  has_many :holdings, dependent: :nullify

  validates :account_id, uniqueness: { scope: :provider_type }
  validates :provider_id, uniqueness: { scope: :provider_type }

  validate :financekit_has_exclusive_writer, if: :link_changed?

  # Also cover saves that bypass validation, such as update_attribute. Keep
  # the lock through commit, before touching the link row itself.
  before_save :admit_routing_change, if: :link_changed?

  # Run before the holdings association's dependent nullify callback.
  before_destroy :fence_link_destruction, prepend: true

  # When unlinking a CoinStats account, also destroy the CoinstatsAccount record
  # so it doesn't remain orphaned and count as "needs setup".
  # Other providers may legitimately enter a "needs setup" state.
  after_destroy :destroy_coinstats_provider_account, if: :coinstats_provider?

  # An on-chain tracking row IS the link: unlike a bank connection there is
  # nothing to reconnect to and nothing worth keeping. Left behind by a generic
  # unlink it stops syncing, because the syncer only reads linked rows, while
  # its partial unique index still holds the (item, chain, address, asset) slot
  # — so linking that same asset again would collide with a row nothing shows.
  # The Sure account and its holdings are untouched and carry on as manual.
  after_destroy :destroy_onchain_provider_account, if: :onchain_provider?

  # Returns the provider adapter for this connection
  def adapter
    Provider::Factory.create_adapter(provider, account: account)
  end

  # Convenience method to get provider name
  # Delegates to the adapter for consistency, falls back to underscored provider_type
  def provider_name
    adapter&.provider_name || provider_type.underscore
  end

  private

    def link_changed?
      new_record? || will_save_change_to_account_id? || will_save_change_to_provider_id? || will_save_change_to_provider_type?
    end

    def lock_routing_accounts
      wallet_ids = lock_coinbase_wallets([ provider_type_in_database, provider_id_in_database ], [ provider_type, provider_id ])
      if provider_type == "CoinbaseAccount" && !wallet_ids.include?(provider_id)
        errors.add(:provider, "no longer exists")
        raise ActiveRecord::RecordInvalid.new(self)
      end
      statuses = Account.where(id: [ account_id, account_id_in_database ].compact.uniq).order(:id).lock.pluck(:id, :status).to_h
      unless new_record?
        # A partial UPDATE must not move a newer provider/account route using
        # the unchanged attributes of a stale object. Recheck after every wait
        # and retain the link lock through commit, after source/account locks.
        unless lock_unchanged_route?
          errors.add(:base, "Link route changed; reload and try again")
          raise ActiveRecord::RecordInvalid.new(self)
        end
      end
      statuses
    end

    def lock_unchanged_route?(allow_missing_association: false)
      expected = [ account_id_in_database, provider_type_in_database, provider_id_in_database ]
      persisted = self.class.uncached { self.class.where(id: id).lock.pick(:account_id, :provider_type, :provider_id) }
      return true if persisted == expected

      allow_missing_association && persisted.nil? && association_owner_unlinked?
    end

    def association_owner_unlinked?
      owner = destroyed_by_association&.active_record
      if owner == Account && destroyed_by_association.name == :account_providers
        self.class.where(account_id: account_id_in_database).none?
      elsif owner&.polymorphic_name == provider_type_in_database && destroyed_by_association.name == :account_provider
        self.class.where(provider_type: provider_type_in_database, provider_id: provider_id_in_database).none?
      else
        false
      end
    end

    def admit_routing_change
      # Only the destination is acquiring a route. Read its status from the
      # locked row, not the possibly stale associated Account instance.
      return unless lock_routing_accounts[account_id] == "pending_deletion"

      errors.add(:account, "is pending deletion")
      raise ActiveRecord::RecordInvalid.new(self)
    end

    def lock_coinbase_wallets(*routes)
      # Publication locks even unlinked source wallets before native accounts.
      # Take the same fence during validation, not just in before_save.
      ids = routes.filter_map { |type, id| id if type == "CoinbaseAccount" }
      ids.any? ? CoinbaseAccount.lock_link_wallets!(*ids) : []
    end

    def fence_link_destruction
      lock_coinbase_wallets([ provider_type_in_database, provider_id_in_database ])
      wallet = Account.lock.find_by(id: account_id_in_database)
      # A stale destroy must not nullify holdings or delete a newer route after
      # waiting for the canonical source/account locks. A parent cascade may
      # discard an already removed cached child only when no replacement exists.
      unless new_record? || lock_unchanged_route?(allow_missing_association: true)
        errors.add(:base, "Link route changed; reload and try again")
        throw :abort
      end
      return unless wallet && provider_type_in_database == "TradeRepublicAccount"

      # Remember exact TR snapshots and the protected manual observations for
      # those positions before nullify removes the scope that identified them.
      # Do not repurpose either holding lock or the external source ID.
      owned = wallet.holdings.where(account_provider_id: id)
      provider_ids = owned.pluck(:id)
      return if provider_ids.empty?

      locks = wallet.locked_attributes || {}
      manual_ids = Holding.unowned_snapshots_for(wallet, owned).pluck(:id)
      wallet.update_columns(locked_attributes: locks.merge(
        DETACHED_TRADE_REPUBLIC_HOLDING_IDS => locks.fetch(DETACHED_TRADE_REPUBLIC_HOLDING_IDS, []) | provider_ids,
        DETACHED_TRADE_REPUBLIC_MANUAL_IDS => locks.fetch(DETACHED_TRADE_REPUBLIC_MANUAL_IDS, []) | manual_ids
      ))
    end

    def financekit_has_exclusive_writer
      # belongs_to :account already reports a missing account; bail out rather
      # than dereference it below.
      return if account.nil?
      # Every provider link takes the same canonical-account lock. This closes
      # the race between FinanceKit mapping and another provider's setup flow.
      lock_routing_accounts
      others = self.class.where(account_id: account_id).where.not(id: id)
      conflict = provider_type == "FinancekitAccountLineage" ? others.exists? : others.where(provider_type: "FinancekitAccountLineage").exists?
      errors.add(:account, "already has an exclusive FinanceKit publisher") if conflict
      if provider_type == "FinancekitAccountLineage" && provider&.family_id != account.family_id
        errors.add(:account, "must belong to the FinanceKit enrollment family")
      end
    end

    def coinstats_provider?
      provider_type == "CoinstatsAccount"
    end

    def destroy_coinstats_provider_account
      provider&.destroy
    end

    def onchain_provider?
      provider_type == "OnchainWalletAccount"
    end

    def destroy_onchain_provider_account
      # Skipped only when the row is the one destroying this link, through its
      # own dependent: :destroy — answering that by destroying the row again
      # would go round in circles. The account destroys this link by association
      # too, and there the row must follow: a guard reading nothing but
      # `destroyed_by_association` could not tell the two apart, and left the
      # row behind with no account to track.
      return if destroyed_by_association&.active_record == OnchainWalletAccount

      provider&.destroy
    end
end
