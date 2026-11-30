defmodule DayEx.LunarTest do
  use ExUnit.Case, async: true

  alias DayEx.Lunar

  test "published civil dates identify the lunar year, numbered month and occurrence" do
    for {date, year, month, day, leap} <- [
          {~D[1900-01-31], 1900, 1, 1, false},
          {~D[1901-01-01], 1900, 11, 11, false},
          {~D[2023-02-20], 2023, 2, 1, false},
          {~D[2023-03-21], 2023, 2, 30, false},
          {~D[2023-03-22], 2023, 2, 1, true},
          {~D[2023-04-19], 2023, 2, 29, true},
          {~D[2023-04-20], 2023, 3, 1, false},
          {~D[2024-02-09], 2023, 12, 30, false},
          {~D[2024-02-10], 2024, 1, 1, false},
          {~D[2024-09-17], 2024, 8, 15, false},
          {~D[2033-11-22], 2033, 11, 1, false},
          {~D[2033-12-22], 2033, 11, 1, true},
          {~D[2034-01-20], 2033, 12, 1, false},
          {~D[2057-09-28], 2057, 8, 30, false},
          {~D[2057-09-29], 2057, 9, 1, false},
          {~D[2101-01-28], 2100, 12, 29, false}
        ] do
      lunar = %Lunar{year: year, month: month, day: day, leap_month: leap}
      assert DayEx.to_lunar(date) == {:ok, lunar}
      assert DayEx.from_lunar(year, month, day, leap_month: leap) == DayEx.parse(date)
    end
  end

  test "Chinese labels and zodiac change on lunar New Year" do
    {:ok, eve} = DayEx.to_lunar(~D[2024-02-09])
    {:ok, new_year} = DayEx.to_lunar(~D[2024-02-10])
    {:ok, leap} = DayEx.to_lunar(~D[2023-04-19])
    assert Lunar.format(eve) == "癸卯年腊月三十"
    assert Lunar.zodiac(eve) == "兔"
    assert Lunar.format(new_year) == "甲辰年正月初一"
    assert Lunar.sexagenary_year(new_year) == "甲辰"
    assert Lunar.zodiac(new_year) == "龙"
    assert Lunar.format(leap) == "癸卯年闰二月廿九"
  end

  test "instants change lunar date at midnight in Beijing standard time" do
    eve = DayEx.to_lunar(~D[2024-02-09])
    new_year = DayEx.to_lunar(~D[2024-02-10])
    assert DayEx.to_lunar(~U[2024-02-09 15:59:59.999999Z]) == eve
    assert DayEx.to_lunar(~U[2024-02-09 16:00:00Z]) == new_year
    assert DayEx.to_lunar(~N[2024-02-09 23:59:59]) == eve

    local = DayEx.tz("2024-02-09T08:00:00", "America/Los_Angeles")
    assert DayEx.to_lunar(local) == new_year

    # Shanghai clocks observed summer time in 1988. The almanac uses UTC+08 year round.
    summer = DayEx.tz("1988-07-15T15:30:00Z", "Asia/Shanghai")
    assert DayEx.to_date(summer) == ~D[1988-07-16]
    assert DayEx.to_lunar(summer) == DayEx.to_lunar(~D[1988-07-15])
  end

  test "reverse conversion returns a civil date at naive midnight" do
    assert {:ok, regular} = DayEx.from_lunar(2023, 2, 1)
    assert {:ok, leap} = DayEx.from_lunar(2023, 2, 1, leap_month: true)
    assert regular.datetime == ~N[2023-02-20 00:00:00]
    assert leap.datetime == ~N[2023-03-22 00:00:00]
  end

  test "rejects an invalid occurrence, short month or malformed numeric fields" do
    assert DayEx.from_lunar(2023, 2, 30, leap_month: true) == {:error, :invalid_lunar_date}
    assert DayEx.from_lunar(2024, 2, 1, leap_month: true) == {:error, :invalid_lunar_date}
    assert DayEx.from_lunar(2023, 2, 1, leap_month: 1) == {:error, :invalid_lunar_date}
    assert DayEx.from_lunar(2023, 2, 1, leap: true) == {:error, :invalid_lunar_date}
    assert DayEx.from_lunar(2024, 1, 30) == {:error, :invalid_lunar_date}

    for {year, month, day} <- [{nil, 1, 1}, {2024, 13, 1}, {2024, 1, 0}, {2024, 1, "1"}] do
      assert DayEx.from_lunar(year, month, day) == {:error, :invalid_lunar_date}
    end
  end

  test "reports the supported range in both directions" do
    assert Lunar.supported_range() == Date.range(~D[1900-01-31], ~D[2101-01-28])
    assert DayEx.to_lunar(~D[1900-01-30]) == {:error, :out_of_range}
    assert DayEx.to_lunar(~U[2101-01-28 16:00:00Z]) == {:error, :out_of_range}
    assert DayEx.from_lunar(1899, 12, 30) == {:error, :out_of_range}
    assert DayEx.from_lunar(2101, 1, 1) == {:error, :out_of_range}
  end

  test "every supported civil day matches the source almanac and round-trips" do
    digest =
      Enum.reduce(Lunar.supported_range(), :crypto.hash_init(:sha256), fn date, hash ->
        assert {:ok, lunar} = DayEx.to_lunar(date)
        assert Lunar.to_date(lunar) == {:ok, date}
        assert DayEx.from_lunar(lunar) == DayEx.parse(date)
        row = "#{date}\t#{lunar.year}\t#{lunar.month}\t#{lunar.leap_month}\t#{lunar.day}\n"
        :crypto.hash_update(hash, row)
      end)

    # SHA-256 of the daily TSV expanded independently from the pinned .NET source.
    # Swapping two month lengths could otherwise still pass a full round-trip test.
    assert Base.encode16(:crypto.hash_final(digest), case: :lower) ==
             "28304a3f19a1e9bfd5c1d672191092581757bd79c36d07e4c52916ddf362fb97"
  end
end
