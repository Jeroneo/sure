module TradeRepublicItem::Unlinking
  extend ActiveSupport::Concern

  def unlink_all!(dry_run: false)
    results = []

    trade_republic_accounts.find_each do |provider_account|
      scope = AccountProvider.where(provider_type: "TradeRepublicAccount", provider_id: provider_account.id)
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
        ActiveRecord::Base.transaction do
          # Match publication's account-first order before any link or holding writes.
          account_ids = routes.values.uniq
          Account.where(id: account_ids).order(:id).lock.pluck(:id)

          # Use only the captured routes; a relink while waiting must not be destroyed.
          links = scope.where(id: link_ids, account_id: account_ids).lock.to_a
          unless links.to_h { |link| [ link.id, link.account_id ] } == routes
            raise ActiveRecord::RecordNotFound, "Trade Republic provider links changed during bulk unlink"
          end

          # Let dependent nullify run after the destroy fence sees the attached holdings.
          links.each(&:destroy!)
        end
      rescue => e
        DebugLogEntry.capture(
          category: "sync",
          level: "error",
          message: "TradeRepublicItem Unlinker: failed to fully unlink provider account ##{provider_account.id} " \
                   "(links=#{link_ids.inspect}): #{e.class} - #{e.message}",
          source: "trade_republic",
          family: family,
          provider_key: "trade_republic"
        )
        result[:error] = e.message
      end
    end

    results
  end
end
