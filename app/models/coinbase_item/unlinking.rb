# frozen_string_literal: true

module CoinbaseItem::Unlinking
  # Concern that encapsulates unlinking logic for a Coinbase item.
  extend ActiveSupport::Concern

  # Idempotently remove all connections between this Coinbase item and local accounts.
  # - Detaches any AccountProvider links for each CoinbaseAccount
  # - Detaches Holdings that point at the AccountProvider links
  # Returns a per-account result payload for observability
  def unlink_all!(dry_run: false)
    results = []

    coinbase_accounts.find_each do |provider_account|
      scope = AccountProvider.where(provider_type: CoinbaseAccount.name, provider_id: provider_account.id).order(:id)
      routes = scope.pluck(:id, :account_id).to_h
      link_ids = routes.keys
      result = {
        provider_account_id: provider_account.id,
        name: provider_account.name,
        provider_link_ids: link_ids
      }
      results << result

      next if dry_run || link_ids.empty?

      begin
        AccountProvider.transaction(requires_new: true) do
          wallet_ids = CoinbaseAccount.lock_link_wallets!(provider_account.id)
          Account.where(id: routes.values).order(:id).lock.pluck(:id)
          AccountProvider.where(id: link_ids).order(:id).lock.pluck(:id)

          # Reread routes, not just IDs: a link can move in place while we wait.
          links = AccountProvider.uncached { scope.to_a }
          if wallet_ids.empty? || links.to_h { |link| [ link.id, link.account_id ] } != routes
            raise ActiveRecord::RecordNotDestroyed, "Coinbase links changed while unlinking; try again"
          end

          links.each(&:destroy!) # The dependent callback detaches holdings.
        end
      rescue StandardError => e
        Rails.logger.warn(
          "CoinbaseItem Unlinker: failed to fully unlink provider account ##{provider_account.id} (links=#{link_ids.inspect}): #{e.class} - #{e.message}"
        )
        # Record error for observability; continue with other accounts
        result[:error] = e.message
      end
    end

    results
  end
end
