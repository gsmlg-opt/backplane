defmodule DayEx.Locale.Zh do
  @moduledoc "Chinese locale for DayEx."
  @behaviour DayEx.Locale

  @impl true
  def months_full, do: ~w(一月 二月 三月 四月 五月 六月 七月 八月 九月 十月 十一月 十二月)

  @impl true
  def months_short, do: ~w(1月 2月 3月 4月 5月 6月 7月 8月 9月 10月 11月 12月)

  @impl true
  def weekdays_full, do: ~w(星期日 星期一 星期二 星期三 星期四 星期五 星期六)

  @impl true
  def weekdays_short, do: ~w(周日 周一 周二 周三 周四 周五 周六)

  @impl true
  def weekdays_min, do: ~w(日 一 二 三 四 五 六)

  @impl true
  def formats do
    %{
      "LT" => "HH:mm",
      "LTS" => "HH:mm:ss",
      "L" => "YYYY/MM/DD",
      "LL" => "YYYY年M月D日",
      "LLL" => "YYYY年M月D日 HH:mm",
      "LLLL" => "YYYY年M月D日dddd HH:mm",
      "l" => "YYYY/M/D",
      "ll" => "YYYY年M月D日",
      "lll" => "YYYY年M月D日 HH:mm",
      "llll" => "YYYY年M月D日ddd HH:mm"
    }
  end

  @impl true
  def calendar do
    %{
      last_day: "[昨天] LT",
      same_day: "[今天] LT",
      next_day: "[明天] LT",
      last_week: &week_label/2,
      next_week: &week_label/2,
      same_else: "L"
    }
  end

  defp week_label(target, reference) do
    target_week = Date.beginning_of_week(DayEx.to_date(target))
    reference_week = Date.beginning_of_week(DayEx.to_date(reference))

    case Date.compare(target_week, reference_week) do
      :lt -> DayEx.format(target, "[上]ddd LT")
      :eq -> DayEx.format(target, "[本]ddd LT")
      :gt -> DayEx.format(target, "[下]ddd LT")
    end
  end

  @impl true
  def relative_time do
    %{
      s: "几秒",
      m: "1 分钟",
      mm: "%d 分钟",
      h: "1 小时",
      hh: "%d 小时",
      d: "1 天",
      dd: "%d 天",
      M: "1 个月",
      MM: "%d 个月",
      y: "1 年",
      yy: "%d 年"
    }
  end

  @impl true
  def ordinal(n), do: "#{n}日"

  @impl true
  def week_start, do: 1

  @impl true
  def meridiem_upper, do: {"上午", "下午"}

  @impl true
  def meridiem_lower, do: {"上午", "下午"}
end
