class CoinbaseAccount < ApplicationRecord
  include CurrencyNormalizable, Encryptable

  # Encrypt raw payloads if ActiveRecord encryption is configured
  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
  end

  belongs_to :coinbase_item

  # New association through account_providers
  has_one :account_provider, as: :provider, dependent: :destroy
  has_one :account, through: :account_provider, source: :account
  has_one :linked_account, through: :account_provider, source: :account

  validates :name, :currency, presence: true
  validates :account_id, uniqueness: { scope: :coinbase_item_id, allow_nil: true }

  # Helper to get account using account_providers system
  def current_account
    account
  end

  # Create or update the AccountProvider link for this coinbase_account
  def ensure_account_provider!(linked_account = nil)
    with_lock do
      acct = linked_account || current_account
      next unless acct

      AccountProvider.find_or_initialize_by(provider_type: "CoinbaseAccount", provider_id: id).tap do |provider|
        provider.account = acct
        provider.save!
      end
    end
  rescue => e
    Rails.logger.warn("Coinbase provider link ensure failed for #{id}: #{e.class} - #{e.message}")
    nil
  end

  # A fetched snapshot is authorized for this exact native account and link,
  # never whatever current_account happens to resolve to at write time.
  PublicationRoute = Data.define(:wallet_id, :source_id, :asset, :link_id, :account_id, :family_id, :status, :currency, :exclusive) do
    def eligible?(family)
      exclusive && family_id == family && Account::VISIBLE_STATUSES.include?(status)
    end
  end

  def self.publication_routes(item)
    wallets = item.coinbase_accounts.reorder(:id).to_a
    links = AccountProvider.where(provider_type: name, provider_id: wallets.map(&:id)).includes(:account).index_by(&:provider_id)
    account_links = AccountProvider.where(account_id: links.values.map(&:account_id)).group(:account_id).count
    wallets.filter_map do |wallet|
      link = links[wallet.id]
      next unless link

      account = link.account
      exclusive = account.accountable_type == "Crypto" && !account.plaid_account_id && !account.simplefin_account_id && account_links[account.id] == 1
      PublicationRoute.new(wallet.id, wallet.account_id, wallet.currency, link.id, account.id, account.family_id, account.status, account.currency, exclusive)
    end
  end

  # AccountProvider's Coinbase-specific mutation hook may use this before
  # locking native accounts, including inserts for a previously unlinked source.
  def self.lock_link_wallets!(*ids)
    where(id: ids.compact.uniq).order(:id).lock.pluck(:id)
  end

  # Caller holds the item lock. Lock native accounts before AccountProvider
  # rows (the link-writer order), and hold all locks until the outer commit.
  def self.lock_publication_routes!(item, expected)
    coinbase_accounts = item.coinbase_accounts.reorder(:id).lock.to_a.index_by(&:id)
    accounts = Account.where(id: expected.map(&:account_id)).order(:id).lock.to_a.index_by(&:id)
    AccountProvider.where(id: expected.map(&:link_id)).order(:id).lock.pluck(:id)
    unless uncached { publication_routes(item) } == expected
      raise CoinbaseItem::Importer::IncompleteSnapshot, "Coinbase linked source ownership changed while fetching its snapshot; refresh again"
    end
    [ coinbase_accounts, accounts ]
  end

  def upsert_coinbase_snapshot!(account_snapshot)
    # Convert to symbol keys or handle both string and symbol keys
    snapshot = account_snapshot.with_indifferent_access

    # Map Coinbase field names to our field names
    update!(
      current_balance: snapshot[:balance] || snapshot[:current_balance],
      currency: parse_currency(snapshot[:currency]) || "USD",
      name: snapshot[:name],
      account_id: snapshot[:id]&.to_s,
      account_status: snapshot[:status],
      provider: snapshot[:provider],
      institution_metadata: {
        name: snapshot[:institution_name],
        logo: snapshot[:institution_logo]
      }.compact,
      raw_payload: account_snapshot
    )
  end

  def upsert_coinbase_transactions_snapshot!(transactions_snapshot)
    assign_attributes(
      raw_transactions_payload: transactions_snapshot
    )

    save!
  end

  private

    def log_invalid_currency(currency_value)
      Rails.logger.warn("Invalid currency code '#{currency_value}' for Coinbase account #{id}, defaulting to USD")
    end
end
