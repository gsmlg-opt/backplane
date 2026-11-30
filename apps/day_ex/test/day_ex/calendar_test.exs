defmodule DayEx.Locale.Calendarlegacy do
  @moduledoc false
  def formats, do: %{"L" => "D/M/YYYY"}
end

defmodule DayEx.CalendarTest do
  use ExUnit.Case, async: true

  test "Day.js calendar windows include day six and end at day seven on each side" do
    reference = DayEx.parse!(~N[2024-03-10 23:55:00])

    for {offset, expected} <- [
          {-7, "03/03/2024"},
          {-6, "Last Monday at 3:04 PM"},
          {-2, "Last Friday at 3:04 PM"},
          {-1, "Yesterday at 3:04 PM"},
          {0, "Today at 3:04 PM"},
          {1, "Tomorrow at 3:04 PM"},
          {2, "Tuesday at 3:04 PM"},
          {6, "Saturday at 3:04 PM"},
          {7, "03/17/2024"}
        ] do
      target = DayEx.parse!(~N[2024-03-10 15:04:00]) |> DayEx.add(offset, :day)
      assert DayEx.calendar(target, reference) == expected
    end
  end

  test "a partial format map can supply literals, tokens and render functions" do
    target = DayEx.parse!(~N[2024-01-01 09:30:00]) |> DayEx.locale(:zh)
    reference = DayEx.parse!(~N[2023-12-31 23:59:59])

    assert DayEx.calendar(target, reference, %{next_day: "[预约] HH:mm"}) == "预约 09:30"
    assert DayEx.calendar(target, reference, %{same_day: "[预约]"}) == "明天 09:30"

    formats = %{next_day: fn ^target, ^reference -> "YYYY" end}
    assert DayEx.calendar(target, reference, formats) == "YYYY"
  end

  test "Chinese nearby weekdays refer to the correct Monday-based week" do
    reference = DayEx.parse!(~D[2024-11-27])

    for {offset, text} <- [
          {-6, "上周四 00:00"},
          {-2, "本周一 00:00"},
          {-1, "昨天 00:00"},
          {0, "今天 00:00"},
          {2, "本周五 00:00"},
          {6, "下周二 00:00"},
          {7, "2024/12/04"}
        ] do
      target = reference |> DayEx.add(offset, :day) |> DayEx.locale(:zh)
      assert DayEx.calendar(target, reference) == text
    end
  end

  test "a custom locale predating calendar templates keeps its date format" do
    reference = DayEx.parse!(~D[2024-03-10])
    target = DayEx.parse!(~D[2024-04-02]) |> DayEx.locale(:calendarlegacy)

    assert DayEx.calendar(target, reference) == "2/4/2024"
  end

  test "calendar labels and time formats follow the target locale" do
    reference = DayEx.parse!(~D[2024-03-10])
    target = DayEx.parse!(~N[2024-03-10 15:04:00])

    for {locale, text} <- [
          {:de, "Heute um 15:04 Uhr"},
          {:es, "hoy, 15:04"},
          {:fr, "Aujourd’hui à 15:04"},
          {:ja, "今日 15:04"},
          {:ko, "오늘 오후 3:04"},
          {:unknown, "Today at 3:04 PM"}
        ] do
      assert target |> DayEx.locale(locale) |> DayEx.calendar(reference) == text
    end
  end

  test "two zoned values compare civil dates in the target's time zone" do
    target = DayEx.tz("2024-06-01T00:15:00", "Asia/Shanghai")
    reference = DayEx.parse!(~U[2024-05-31 16:30:00Z])

    assert DayEx.today?(target, reference)
    refute DayEx.tomorrow?(target, reference)
    assert DayEx.calendar(target, reference) == "Today at 12:15 AM"

    formats = %{same_day: fn _, ref -> DayEx.format(ref, "YYYY-MM-DD HH:mm Z") end}
    assert DayEx.calendar(target, reference, formats) == "2024-06-01 00:30 +08:00"
  end

  test "a naive operand keeps the two wall dates for comparisons" do
    target = DayEx.tz("2024-06-01T00:15:00", "Asia/Shanghai")
    reference = DayEx.parse!(~N[2024-05-31 23:59:59])

    assert DayEx.tomorrow?(target, reference)
    assert DayEx.yesterday?(reference, target)
    refute DayEx.today?(target, reference)
    assert DayEx.calendar(target, reference) == "Tomorrow at 12:15 AM"
  end

  test "calendar days span short and long days at DST transitions" do
    zone = "America/New_York"
    spring = DayEx.tz("2024-03-10T00:30:00", zone)
    next_day = DayEx.tz("2024-03-11T00:15:00", zone)
    fall = DayEx.tz("2024-11-03T00:05:00", zone)
    same_day = DayEx.tz("2024-11-03T23:55:00", zone)

    assert DayEx.tomorrow?(next_day, spring)
    assert DayEx.yesterday?(spring, next_day)
    assert DayEx.calendar(next_day, spring) == "Tomorrow at 12:15 AM"
    assert DayEx.today?(same_day, fall)
    assert DayEx.calendar(same_day, fall) == "Today at 11:55 PM"
  end

  test "the default reference is the current instant" do
    past = DayEx.now() |> DayEx.subtract(14, :day)
    assert DayEx.calendar(past) == DayEx.format(past, "L")
    assert DayEx.calendar(past, nil, %{same_else: "[past]"}) == "past"
    refute DayEx.today?(past)
    refute DayEx.yesterday?(past)
    refute DayEx.tomorrow?(past)
  end
end
