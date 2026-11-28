require "test_helper"

class UI::Account::GainDateFrameTest < ViewComponent::TestCase
  setup do
    travel_to Time.utc(2026, 11, 27, 18)
    @account = accounts(:investment)
    @first = Date.new(2026, 11, 25)
    @last = @first + 2.days
    @period = Period.custom(start_date: @first, end_date: @last)
  end

  test "an all-null dated series mounts a date frame with its actual dates and no gain amounts" do
    dates = (@first..@last).to_a
    render_gains(dates)

    assert_selector "p.text-3xl", exact_text: "Unavailable"
    assert_text I18n.t("UI.account.chart.no_data_available")
    selector = "#lineChart[data-controller='time-series-chart'][data-time-series-chart-selectable-value='true']"
    assert_selector selector
    frame = page.find(selector)
    payload = JSON.parse(frame["data-time-series-chart-data-value"])
    assert_equal dates.map(&:iso8601), payload.fetch("values").pluck("date")
    assert_equal [ nil, nil, nil ], payload.fetch("values").pluck("value")
  end

  test "no dated points or a single unavailable date do not offer a range selector" do
    [ [], [ @first ] ].each do |dates|
      render_gains(dates)

      assert_text I18n.t("UI.account.chart.no_data_available")
      assert_no_selector "[data-controller='time-series-chart']"
    end
  end

  private
    def render_gains(dates)
      values = dates.map { |date| Series::Value.new(date: date, date_formatted: Series.format_date(date), value: nil, trend: nil) }
      series = Series.new(start_date: @first, end_date: @last, interval: "1 day", values: values)
      series.stubs(:trend).returns(nil)
      component = UI::Account::Chart.new(account: @account, view: "gains", period: @period)
      component.stubs(:series).returns(series)
      render_inline(component)
    end
end
