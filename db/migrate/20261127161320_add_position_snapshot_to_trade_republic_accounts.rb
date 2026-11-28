# frozen_string_literal: true

class AddPositionSnapshotToTradeRepublicAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :trade_republic_accounts, :position_snapshot, :jsonb, default: {}, null: false
  end
end
