require "test_helper"

class AccountProviderAssociationCleanupTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @family = families(:dylan_family)
    @account = @family.accounts.create!(name: "Cached link cleanup", currency: "EUR", balance: 60, accountable: Investment.new)
    @item = @family.trade_republic_items.create!(name: "Cached link cleanup", phone_number: "+491****7890")
    @source = @item.trade_republic_accounts.create!(name: "Portfolio", currency: "EUR", kind: :portfolio)
    @link = @source.ensure_account_provider!(@account)
    @account.account_providers.load
    @security = Security.create!(ticker: "CACHED-LINK-CLEANUP", offline: true)
    @holding = @account.holdings.create!(security: @security, date: Date.current, currency: "EUR", qty: 2,
      price: 30, amount: 60, account_provider: @link, cost_basis: 10, cost_basis_locked: true)
  end

  teardown do
    @source.reload.destroy! if TradeRepublicAccount.exists?(@source.id)
    @item.reload.destroy!
    @account.reload.destroy! if Account.exists?(@account.id)
    @security.destroy!
  end

  test "provider cascade can discard a cached link already removed without changing retained holdings" do
    remove_link_without_refreshing_owners
    before = @holding.reload.attributes

    assert_nothing_raised { @source.destroy! }

    refute TradeRepublicAccount.exists?(@source.id)
    assert Account.exists?(@account.id)
    assert_equal before, @holding.reload.attributes
  end

  test "account cascade can discard a cached link already removed without deleting the provider" do
    remove_link_without_refreshing_owners

    assert_nothing_raised { @account.destroy! }

    refute Account.exists?(@account.id)
    refute Holding.exists?(@holding.id)
    assert TradeRepublicAccount.exists?(@source.id)
  end

  test "a standalone stale destroy still refuses an already removed link" do
    remove_link_without_refreshing_owners
    before = @holding.reload.attributes

    error = assert_raises(ActiveRecord::RecordNotDestroyed) { @link.destroy! }

    assert_includes error.record.errors[:base], "Link route changed; reload and try again"
    assert_equal before, @holding.reload.attributes
    assert TradeRepublicAccount.exists?(@source.id)
  end

  test "provider cascade does not trust cached absence after a replacement commits on another connection" do
    remove_link_without_refreshing_owners
    AccountProvider.cache do
      scope = AccountProvider.where(provider_type: "TradeRepublicAccount", provider_id: @source.id)
      refute scope.exists?
      replacement = Thread.new do
        AccountProvider.connection_pool.with_connection do
          AccountProvider.create!(account_id: @account.id, provider_type: "TradeRepublicAccount", provider_id: @source.id)
        end
      end.value
      refute scope.exists?, "fixture must retain its cached absence on the original connection"
      before = current_state

      assert_raises(ActiveRecord::RecordNotDestroyed) { @source.destroy! }

      assert_equal before, current_state
      assert AccountProvider.uncached { AccountProvider.exists?(replacement.id) }
    end
  end

  [ :provider, :account ].each do |owner|
    test "#{owner} cascade refuses a cached missing link when a replacement is attached" do
      remove_link_without_refreshing_owners
      replacement = AccountProvider.create!(account: Account.find(@account.id), provider: TradeRepublicAccount.find(@source.id))
      @holding.update!(account_provider: replacement)
      before = current_state
      assert_equal @link.id, @source.account_provider.id
      assert_equal [ @link.id ], @account.account_providers.map(&:id)

      assert_raises(ActiveRecord::RecordNotDestroyed) { (owner == :provider ? @source : @account).destroy! }

      assert_equal before, current_state
      assert_equal replacement.id, @holding.reload.account_provider_id
    end
  end

  private
    def remove_link_without_refreshing_owners
      AccountProvider.find(@link.id).destroy!
      refute AccountProvider.exists?(@link.id)
      refute @link.destroyed?
      assert @source.association(:account_provider).loaded?
      assert @account.association(:account_providers).loaded?
    end

    def current_state
      [ Account.find(@account.id).attributes, TradeRepublicAccount.find(@source.id).attributes,
        AccountProvider.where(account_id: @account.id).order(:id).map(&:attributes), @holding.reload.attributes ]
    end
end
