class Family::FinancialLifecycleFence
  ClosureChanged = Class.new(StandardError)
  NOWAIT = "FOR UPDATE NOWAIT".freeze
  EARLY_ITEMS = %i[financekit_items coinbase_items].freeze

  def initialize(family, provider_items: nil)
    @family = family
    @destroying_family = provider_items.nil?
    @provider_items = provider_items || family.class.reflect_on_all_associations(:has_many).filter_map do |item|
      item.name if item.options[:dependent] == :destroy && item.name.to_s.end_with?("_items")
    end
  end

  # The caller's transaction owns the locks through its destructive callbacks.
  def lock!
    Family.uncached do
      family_scope = Family.where(id: @family.id)
      # FinanceKit's item-first inbox can write a family FK (e.g. a conflict).
      # Serialize family writers without blocking that FK while draining it.
      family_scope.lock("FOR NO KEY UPDATE").sole
      item_scopes = @provider_items.index_with { |name| @family.association(name).scope }
      early, other = item_scopes.partition { |name, _| EARLY_ITEMS.include?(name) }.map(&:to_h)
      financekit_ids = lock_ids(early.fetch(:financekit_items))
      # User#transfer_to_family! takes multiple provider items by UUID across
      # types, so never wait on Coinbase while retaining FinanceKit items.
      coinbase_ids = lock_ids(early.fetch(:coinbase_items), financekit_ids.empty? ? true : NOWAIT)
      items = { financekit_items: financekit_ids, coinbase_items: coinbase_ids }
      sources = CoinbaseAccount.where(coinbase_item_id: items.fetch(:coinbase_items))
      source_ids = lock_ids(sources)
      accounts = Account.where(family_id: @family.id)
      account_ids = accounts.order(:id).ids
      routes = capture_routes(account_ids, source_ids)
      check!(routes.all? do |_, account_id, type, provider_id|
        account_ids.include?(account_id) && (type != "CoinbaseAccount" || source_ids.include?(provider_id))
      end)
      check!(lock_ids(accounts.where(id: account_ids)) == account_ids)

      # TR publication/linking takes native accounts before source rows.
      # SimpleFIN has both orders (relink vs stale-account deletion). Do not
      # wait for another provider's item/source while holding native accounts.
      other.sort_by(&:first).each do |name, scope|
        items[name] = lock_ids(scope, NOWAIT)
        lock_other_sources(scope.klass, items.fetch(name))
      end
      users = @family.association(:users).scope
      lock_ids(users, NOWAIT) if @destroying_family
      check!(lock_ids(AccountProvider.where(id: routes.map(&:first)), NOWAIT) == routes.map(&:first))

      # Close FK admission after draining the publishers. Do not wait for an
      # in-flight insertion that may itself be waiting for a row we hold.
      family_scope.lock(NOWAIT).sole
      check!(accounts.order(:id).ids == account_ids && sources.order(:id).ids == source_ids &&
        item_scopes.all? { |name, scope| scope.reorder(:id).ids == items.fetch(name) } &&
        capture_routes(account_ids, source_ids) == routes)
      (item_scopes.keys + %i[accounts users financekit_account_lineages financekit_conflicts]).each do |name|
        @family.association(name).reset
      end
    end
  end

  private
    def lock_ids(scope, lock = true)
      scope.reorder(:id).lock(lock).pluck(:id)
    end

    def capture_routes(account_ids, source_ids)
      AccountProvider.where(account_id: account_ids)
        .or(AccountProvider.where(provider_type: "CoinbaseAccount", provider_id: source_ids))
        .order(:id).pluck(:id, :account_id, :provider_type, :provider_id)
    end

    def lock_other_sources(item_class, item_ids)
      return if item_ids.empty?

      item_class.reflect_on_all_associations(:has_many).each do |source|
        next if source.options[:through] || !source.name.to_s.end_with?("_accounts")

        lock_ids(source.klass.where(source.foreign_key => item_ids), NOWAIT)
      end
    end

    def check!(condition)
      raise ClosureChanged, "Family financial routes changed while waiting for lifecycle locks; retry" unless condition
    end
end
