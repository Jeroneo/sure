require "test_helper"
ENV["SURE_GOLD_MARKER"] = "sure-gold:synthetic:v1"
ENV["SURE_GOLD_LOCK_NAME"] = "sure-gold:synthetic:lock"
ENV["SURE_GOLD_NAME"] = "Synthetic physical gold"
ENV["SURE_GOLD_PURCHASE_DATE"] = (Date.current - 14).iso8601
ENV["SURE_GOLD_COST"] = "100.00"
load ENV.fetch("SURE_GOLD_WRITER", File.expand_path("writer.rb", __dir__))

class SureGoldWriterTest < ActiveSupport::TestCase
  setup do
    @target = SureGoldWriter.bootstrap(family_id: families(:dylan_family).id, owner_id: users(:family_admin).id)
    @account = Account.find(@target.fetch("account_id"))
  end

  def quote(price: "3500.02", stamp: (Time.now.utc - 60).iso8601)
    @target.merge("source" => SureGoldWriter::SOURCE, "marker" => SureGoldWriter::MARKER,
                  "currency" => "EUR", "fine_troy_ounces" => "0.25", "quote_updated_at" => stamp,
                  "date" => Time.iso8601(stamp).utc.to_date.iso8601, "price_eur_per_oz" => price,
                  "amount" => (BigDecimal(price) * BigDecimal("0.25")).round(2, BigDecimal::ROUND_HALF_UP).to_s("F"),
                  "source_sha256" => "a" * 64)
  end

  test "bootstrap replays without a second account and preserves known purchase cost" do
    assert_no_difference "Account.count" do
      assert_equal @target, SureGoldWriter.bootstrap(family_id: @target["family_id"], owner_id: @target["owner_id"])
    end
    assert_equal BigDecimal("100.00"), @account.opening_anchor_balance
    assert_equal Date.current - 14, @account.opening_anchor_date
    assert_equal "gold", @account.accountable.subtype
  end

  test "a spot valuation updates market balance without cash transactions or cost changes" do
    result = SureGoldWriter.apply(quote)
    assert_equal "updated", result["status"]
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    assert_equal BigDecimal("875.01"), @account.reload.balance
    assert_equal BigDecimal("100.00"), @account.opening_anchor_balance
    assert_empty @account.transactions
    assert_empty @account.trades
  end

  test "same quote replay creates one dated valuation and no duplicate sync" do
    payload = quote
    SureGoldWriter.apply(payload)
    assert_no_difference [ "Entry.count", "Sync.count" ] do
      result = SureGoldWriter.apply(payload)
      assert_equal "unchanged", result["status"]
      assert_equal 1, result["valuation_count_for_date"]
    end
  end

  test "a revised quote updates the same dated valuation" do
    stamp = (Time.now.utc - 120).iso8601
    SureGoldWriter.apply(quote(stamp: stamp))
    assert_no_difference "Entry.count" do
      SureGoldWriter.apply(quote(price: "3600.00"))
    end
    assert_equal BigDecimal("900"), @account.entries.valuations.find_by!(date: Date.current).amount
  end

  test "out of order dates and timestamps cannot overwrite a newer valuation" do
    payload = quote
    SureGoldWriter.apply(payload)
    [ (Time.now.utc - 3600).iso8601, (Time.now.utc - 86400).iso8601 ].each do |stamp|
      assert_raises(RuntimeError) { SureGoldWriter.apply(quote(price: "3400", stamp: stamp)) }
    end
    assert_equal BigDecimal("875.01"), @account.entries.valuations.find_by!(date: Date.current).amount
  end

  test "manual valuation edits are protected from scheduled overwrites" do
    SureGoldWriter.apply(quote)
    entry = @account.entries.valuations.find_by!(date: Date.current)
    entry.update!(amount: 999)
    assert_raises(RuntimeError) { SureGoldWriter.apply(quote(price: "3600")) }
    assert_equal BigDecimal("999"), entry.reload.amount
  end

  test "wrong family or currency and invalid monetary amounts cannot write" do
    [ { "family_id" => families(:empty).id }, { "currency" => "USD" }, { "amount" => "0" }, { "price_eur_per_oz" => "NaN" } ].each do |change|
      assert_no_difference "Entry.count" do
        assert_raises(RuntimeError) { SureGoldWriter.apply(quote.merge(change)) }
      end
    end
  end

  test "sync completion observer reloads a stale cached row" do
    SureGoldWriter.apply(quote)
    stale = @account.syncs.order(created_at: :desc).first
    assert_equal "pending", stale.status
    Sync.where(id: stale.id).update_all(status: "completed", completed_at: Time.current)
    Sync.stubs(:find).with(stale.id).returns(stale)
    SureGoldWriter.wait_for_sync!(stale.id, timeout: 0)
    assert_equal "completed", stale.status
  end

  test "a late write failure rolls the valuation and sync back together" do
    Entry.any_instance.stubs(:lock_saved_attributes!).raises("injected late failure")
    assert_no_difference [ "Entry.count", "Sync.count" ] do
      assert_raises(RuntimeError) { SureGoldWriter.apply(quote) }
    end
  end
end
