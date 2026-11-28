# Synthetic reviewed roster for tests that focus on one primary while exercising
# the same three native links and six source wallets as normal publication.
class CoinbaseRosterFixture
  attr_reader :roster, :primaries

  def initialize(item, primary:, secondary_id: nil, legacy_eth2_id: "fixture-legacy-eth2", sibling_status: :active)
    @primaries = %w[BTC ETH SOL].to_h do |asset|
      wallet = if primary.currency == asset
        primary
      else
        item.coinbase_accounts.find_or_create_by!(account_id: "fixture-primary-#{asset}") do |record|
          record.assign_attributes(name: asset, currency: asset, current_balance: 0)
        end
      end
      if wallet != primary && !wallet.account_provider
        account = item.family.accounts.create!(name: asset, currency: "EUR", balance: 0, status: sibling_status,
          accountable: Crypto.new(subtype: "exchange"))
        AccountProvider.create!(account: account, provider: wallet)
      end
      [ asset, wallet ]
    end
    btc, eth, sol = @primaries.values_at("BTC", "ETH", "SOL").map(&:account_id)
    eth_secondary = (primary.currency == "ETH" && secondary_id) || "fixture-secondary-ETH"
    sol_secondary = (primary.currency == "SOL" && secondary_id) || "fixture-secondary-SOL"
    @roster = {
      btc => { btc => "BTC" }, eth => { eth => "ETH", eth_secondary => "ETH", legacy_eth2_id => "ETH2" },
      sol => { sol => "SOL", sol_secondary => "SOL" }
    }
  end

  def listing(overrides = [])
    defaults = roster.values.flat_map do |members|
      members.map { |id, asset| { "id" => id, "name" => id, "balance" => { "amount" => "0", "currency" => asset } } }
    end
    (overrides + defaults).uniq { |row| row.fetch("id") }
  end

  # Direct processor tests may need retained legacy details or independently
  # varied wallet quantities. This builds input, not a substitute admission check.
  def cache!(primary, listing:, rows:, **streams)
    history = CoinbaseAccount::ActivityHistory
    primaries.each_value do |wallet|
      id = wallet.account_id
      members = roster.fetch(id)
      payload = (wallet.reload.raw_transactions_payload || {}).merge(
        history::ROSTER_KEY => history.roster_pin(primary: id, asset: wallet.currency, members: members),
        "transactions" => wallet == primary ? rows : [], "fetched_at" => Time.current.iso8601(6),
        "history_scope" => history::TRANSACTION_HISTORY_SCOPE, "transactions_complete" => true,
        "roster_scope" => history::ADMITTED_ROSTER_SCOPE,
        "source_wallets" => listing.select { |row| members.key?(row.fetch("id")) })
      payload.merge!(streams.stringify_keys) if wallet == primary
      wallet.update!(raw_transactions_payload: payload)
    end
  end
end
