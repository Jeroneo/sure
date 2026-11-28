require "application_system_test_case"

class CoinbaseHistoryChartSystemTest < ApplicationSystemTestCase
  setup do
    travel_to Time.utc(2026, 11, 27, 18)
    user = users(:family_admin)
    family = user.family
    family.update!(currency: "USD")
    ExchangeRate.create!(date: Date.current, from_currency: "EUR", to_currency: "USD", rate: 1.1)
    @wallet = family.accounts.create!(name: "Coinbase chart fixture", currency: "EUR", balance: 70, accountable: Crypto.new(subtype: "exchange"))
    item = family.coinbase_items.create!(name: "Chart fixture", api_key: "fixture-key", api_secret: "fixture-secret")
    provider = item.coinbase_accounts.create!(name: "ETH", account_id: "chart-eth", currency: "ETH")
    @wallet.account_providers.create!(provider: provider)
    security = Security.create!(ticker: "CHARTETHEUR", exchange_operating_mic: "BNCX", offline: true)
    @wallet.entries.create!(date: day(20), name: "Fixture purchase", currency: "EUR", amount: 40, source: "coinbase",
      entryable: Trade.new(security: security, qty: 1, price: 40, currency: "EUR", investment_activity_label: "Buy"))
    [ [ 20, 40, 40 ], [ 21, 70, 40 ], [ 22, 80, nil ], [ 23, 40, 40 ], [ 24, 70, 40 ], [ 25, 90, nil ] ].each do |date, price, basis|
      @wallet.holdings.create!(security: security, date: day(date), qty: 1, price: price, amount: price,
        currency: "EUR", cost_basis: basis, cost_basis_source: basis && "calculated")
    end
    sign_in user
  end

  test "gains header and comparison distinguish zero, positive and wholly unavailable ranges" do
    visit_gains(20, 20)
    assert_header "€0.00", "$0.00"

    visit_gains(20, 21)
    assert_header "+€30.00", "+$33.00"
    assert_selector "#lineChart stop.start-color[stop-color='var(--color-success)']", visible: :all
    assert_selector "turbo-frame[id^='chart_details_'] .px-4 .font-mono", text: "€30.00"

    visit_gains(25, 26)
    assert_header "Unavailable"
    assert_text I18n.t("UI.account.chart.no_data_available")
    assert_selector "#lineChart svg .tick text", exact_text: "Nov 25, 2026"
    assert_selector "#lineChart svg .tick text", exact_text: "Nov 26, 2026"
    assert_selector "#lineChart .drag-select-brush .overlay", visible: :all
    assert_no_selector "#lineChart svg path, #lineChart svg circle, #lineChart .chart-tooltip", visible: :all
    assert_no_selector "turbo-frame[id^='chart_details_'] > .px-4 p"
  end

  test "mixed gains render real gaps and do not substitute a neighbor during hover or drag" do
    visit_gains(20, 25)
    assert_header "Unavailable"
    assert_no_selector "turbo-frame[id^='chart_details_'] > .px-4 p"
    assert_selector "#lineChart stop.start-color[stop-color='var(--color-gray)']", visible: :all
    line = find("#lineChart path[stroke='url(#lineChart-split-gradient)']", visible: :all)["d"]
    area = find("#lineChart clipPath path", visible: :all)["d"]
    [ line, area ].each do |path|
      assert_equal 2, path.count("M"), path
      assert_no_match(/NaN|undefined/, path)
    end

    overlay = find("#lineChart .drag-select-brush .overlay", visible: :all)
    # Six evenly spaced days. WebDriver offsets are relative to the center.
    offset = ->(index) { (overlay.native.rect.width * (index / 5.0 - 0.5)).round }
    browser = page.driver.browser

    browser.action.move_to(overlay.native, offset.call(3), 0).perform
    assert_tooltip "€0.00", change: false
    browser.action.move_to(overlay.native, offset.call(4), 0).perform
    assert_tooltip "€30.00", change: true
    browser.action.move_to(overlay.native, offset.call(2), 0).perform
    assert_no_tooltip

    browser.action.move_to(overlay.native, offset.call(1), 0).click_and_hold.perform
    assert_tooltip "€30.00", change: true
    browser.action.move_by(offset.call(2) - offset.call(1), 0).perform
    assert_selector "#lineChart .drag-select-brush .selection", visible: true
    assert_no_tooltip
    browser.action.release.perform
    assert_current_path account_path(@wallet, chart_view: "gains", start_date: day(21), end_date: day(22))
    assert_header "Unavailable"
  end

  test "an entirely unavailable gains window still supports real date-range selection" do
    visit_gains(25, 27)
    assert_header "Unavailable"
    assert_text I18n.t("UI.account.chart.no_data_available")
    assert_selector "#lineChart svg .tick text", exact_text: "Nov 25, 2026"
    assert_selector "#lineChart svg .tick text", exact_text: "Nov 27, 2026"
    assert_no_selector "#lineChart svg path, #lineChart svg circle, #lineChart .chart-tooltip", visible: :all

    overlay = find("#lineChart .drag-select-brush .overlay", visible: :all)
    browser = page.driver.browser
    browser.action.move_to(overlay.native).click_and_hold.perform
    assert_no_selector "#lineChart .chart-tooltip, #lineChart .guideline", visible: :all
    browser.action.move_by((overlay.native.rect.width / 2.0 - 20).round, 0).perform
    assert_selector "#lineChart .drag-select-brush .selection", visible: true
    assert_no_selector "#lineChart .chart-tooltip, #lineChart .guideline, #lineChart svg circle", visible: :all
    browser.action.release.perform

    assert_current_path account_path(@wallet, chart_view: "gains", start_date: day(26), end_date: day(27))
    assert_header "Unavailable"
    assert_selector "#lineChart svg .tick text", exact_text: "Nov 26, 2026"
    assert_selector "#lineChart .drag-select-brush .overlay", visible: :all
  end

  def after_teardown
    super
    # Keep the ordinary Capybara reset, then release remote Grid renderers.
    page.quit if ENV["SELENIUM_REMOTE_URL"].present?
  end

  private
    def day(number)
      Date.new(2026, 11, number)
    end

    def visit_gains(first_day, last_day)
      visit account_path(@wallet, chart_view: "gains", start_date: day(first_day), end_date: day(last_day))
    end

    def assert_header(value, converted = nil)
      within "#chart_account_#{@wallet.id}" do
        assert_selector "p.text-3xl", exact_text: value
        if converted
          assert_selector "p.text-secondary.privacy-sensitive", exact_text: converted
        else
          assert_no_selector "p.text-secondary.privacy-sensitive"
        end
      end
    end

    def assert_tooltip(value, change:)
      within "#lineChart .chart-tooltip[style*='opacity: 1']" do
        assert_selector ".text-primary.tabular-nums", exact_text: value
        assert_selector "span.tabular-nums", count: change ? 1 : 0
      end
      assert_selector "#lineChart .data-point-circle", count: 2
    end

    def assert_no_tooltip
      assert_no_selector "#lineChart .chart-tooltip[style*='opacity: 1'], #lineChart .data-point-circle, #lineChart .guideline", visible: :all
    end
end
