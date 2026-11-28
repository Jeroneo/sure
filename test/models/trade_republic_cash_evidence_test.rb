require "test_helper"

class TradeRepublicCashEvidenceTest < ActiveSupport::TestCase
  setup do
    travel_to Time.utc(2026, 11, 26, 12)
    @item = trade_republic_items(:configured_item)
    @cash = trade_republic_accounts(:cash_account)
    @wallet = @item.family.accounts.create!(name: "Evidence Cash", currency: "CHF", balance: 40, cash_balance: 40,
      accountable: Depository.new)
    @cash.update!(currency: "CHF", current_balance: 40, cash_balance: 40)
    @cash.ensure_account_provider!(@wallet)
    refresh({ "amount" => "40.125", "currency" => "CHF" })
  end

  teardown { travel_back }

  {
    "absent cash" => nil,
    "malformed cash envelope" => "40 CHF",
    "no booked amount" => { "value" => "5", "currency" => "CHF" },
    "missing denomination" => { "amount" => "5" },
    "unqualified zero" => { "amount" => "0" },
    "foreign denomination" => { "amount" => "5", "currency" => "EUR" },
    "malformed denomination" => { "amount" => "5", "currency" => [ "CHF" ] },
    "malformed amount with a tempting fallback" => { "amount" => "bogus", "value" => "5", "currency" => "CHF" },
    "separator in amount" => { "amount" => "1_000.02", "currency" => "CHF" },
    "NaN amount" => { "amount" => "NaN", "currency" => "CHF" },
    "infinite amount" => { "amount" => "Infinity", "currency" => "CHF" },
    "nonzero rounded to zero" => { "amount" => "0.00001", "currency" => "CHF" }
  }.each do |label, cash|
    test "#{label} does not replace prior booked Cash or rotate its anchor" do
      before = financial_state
      travel 1.day
      error = assert_raises(Provider::TradeRepublicClient::MalformedResponse) { refresh(cash) }
      assert_match(/booked cash/i, error.message)
      assert_equal before, financial_state
    end
  end

  test "failed cash domain does not rotate yesterday's anchor with a retained amount" do
    before = financial_state
    travel 1.day
    assert_raises(Provider::TradeRepublicClient::MalformedResponse) do
      refresh({ "amount" => "66", "currency" => "CHF" }, status: "failed")
    end
    assert_equal before, financial_state
  end

  test "matching returned Cash and account metadata cannot relabel an existing wallet" do
    before = financial_state
    assert_raises(Provider::TradeRepublicClient::MalformedResponse) do
      refresh({ "amount" => "66", "currency" => "EUR" }, account_currency: "EUR")
    end
    assert_equal before, financial_state
  end

  test "genuine booked zero changes the same native anchor and never uses available Cash" do
    anchor = @wallet.valuations.current_anchor.sole.entry
    refresh({ "amount" => "0.00", "available_amount" => "17", "currency" => "chf" })

    assert_equal [ 0, 0, "CHF" ], @wallet.reload.slice(:balance, :cash_balance, :currency).values
    assert_equal [ 0, 0, "CHF" ], @cash.reload.slice(:current_balance, :cash_balance, :currency).values
    refreshed_anchor = @wallet.valuations.current_anchor.sole.entry
    assert_equal [ anchor.id, anchor.date, 0, "CHF" ], refreshed_anchor.slice(:id, :date, :amount, :currency).values
  end

  test "unlinked discovery can retain other domains without inventing a booked zero" do
    @cash.destroy!
    import({ "amount" => "5", "currency" => "USD" })
    cash = @item.trade_republic_accounts.find_by!(kind: "cash")
    assert_nil cash.current_balance
    assert_nil cash.cash_balance
    assert trade_republic_accounts(:main_account).reload.holdings_snapshot_complete?
  end

  private
    def refresh(cash, **options)
      import(cash, **options)
      results = @item.reload.process_accounts
      assert results.any? && results.none? { |result| result[:success] == false }, results.inspect
    end

    def import(cash, status: "success", account_currency: "CHF")
      data = {
        "account" => { "brokerage_account_id" => "DE1234", "currency" => account_currency },
        "domain_statuses" => { "account_metadata" => "success", "cash" => status, "portfolio" => "success", "timeline" => "success" },
        "cash" => cash, "positions" => [], "positions_membership_complete" => true,
        "positions_observed_at" => Time.current.iso8601(6), "events" => []
      }
      provider = mock
      provider.expects(:sync).returns(Provider::TradeRepublicClient::Result.new(data: data))
      TradeRepublicItem::Importer.new(@item, provider: provider).import
    end

    def financial_state
      [ @cash.reload.attributes, @wallet.reload.attributes,
        @wallet.entries.order(:id).map(&:attributes), @wallet.valuations.order(:id).map(&:attributes),
        @wallet.balances.order(:id).map(&:attributes) ]
    end
end
