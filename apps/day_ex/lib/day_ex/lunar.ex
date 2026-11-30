defmodule DayEx.Lunar do
  @moduledoc """
  Chinese lunisolar dates, with numbered months and an explicit leap-month flag.

  `from_date/1` and `to_date/1` convert the civil dates in `supported_range/0`.
  An aware datetime is an instant and uses the date at UTC+08:00 (Beijing
  standard time). A naive datetime already supplies a civil date. Conversion
  uses the month starts and lengths shipped with DayEx.
  """

  @enforce_keys [:year, :month, :day]
  defstruct [:year, :month, :day, leap_month: false]

  @type t :: %__MODULE__{
          year: integer(),
          month: 1..12,
          day: 1..30,
          leap_month: boolean()
        }
  @type error :: :out_of_range | :invalid_lunar_date

  @lunar_years 1900..2100
  @first_date ~D[1900-01-31]
  @last_date ~D[2101-01-28]
  @gregorian_days Date.to_gregorian_days(@first_date)..Date.to_gregorian_days(@last_date)

  @external_resource Path.expand("../../priv/chinese_lunar_years.txt", __DIR__)
  @years @external_resource
         |> File.stream!()
         |> Stream.reject(&(String.starts_with?(&1, "#") or String.trim(&1) == ""))
         |> Map.new(fn row ->
           [year, start_date, leap_month | lengths] = String.split(row)
           start_day = start_date |> Date.from_iso8601!() |> Date.to_gregorian_days()
           leap_month = String.to_integer(leap_month)

           {months, _next_year} =
             lengths
             |> Enum.with_index(1)
             |> Enum.map_reduce(start_day, fn {length, position}, first ->
               # The leap occurrence repeats the preceding ordinary month's number.
               shifted = leap_month > 0 and position > leap_month
               month = if shifted, do: position - 1, else: position
               leap = shifted and month == leap_month
               next = first + String.to_integer(length)
               {{{month, leap}, first, next - 1}, next}
             end)

           {String.to_integer(year), {start_day, months}}
         end)

  @stems ~w(甲 乙 丙 丁 戊 己 庚 辛 壬 癸)
  @branches ~w(子 丑 寅 卯 辰 巳 午 未 申 酉 戌 亥)
  @animals ~w(鼠 牛 虎 兔 龙 蛇 马 羊 猴 鸡 狗 猪)
  @month_names ~w(正月 二月 三月 四月 五月 六月 七月 八月 九月 十月 冬月 腊月)
  @day_names ~w(初一 初二 初三 初四 初五 初六 初七 初八 初九 初十
                十一 十二 十三 十四 十五 十六 十七 十八 十九 二十
                廿一 廿二 廿三 廿四 廿五 廿六 廿七 廿八 廿九 三十)

  @doc "Returns the inclusive range of supported Gregorian civil dates."
  @spec supported_range() :: Date.Range.t()
  def supported_range, do: Date.range(@first_date, @last_date)

  @doc "Converts a Gregorian date or datetime to a Chinese lunar date."
  @spec from_date(Date.t() | NaiveDateTime.t() | DateTime.t()) ::
          {:ok, t()} | {:error, :out_of_range}
  def from_date(%Date{} = date), do: from_gregorian_day(Date.to_gregorian_days(date))
  def from_date(%NaiveDateTime{} = naive), do: from_date(NaiveDateTime.to_date(naive))

  def from_date(%DateTime{} = datetime) do
    {utc_seconds, _microsecond} = DateTime.to_gregorian_seconds(datetime)
    from_gregorian_day(Integer.floor_div(utc_seconds + 8 * 3600, 86_400))
  end

  defp from_gregorian_day(day) when day in @gregorian_days do
    # The final lunar year extends into January of the next Gregorian year.
    year = min(Date.from_gregorian_days(day).year, @lunar_years.last)
    {new_year, _months} = year_data(year)
    lunar_year = if day < new_year, do: year - 1, else: year
    {_, months} = year_data(lunar_year)
    {{month, leap}, first, _} = Enum.find(months, fn {_, _, last} -> day <= last end)
    {:ok, %__MODULE__{year: lunar_year, month: month, day: day - first + 1, leap_month: leap}}
  end

  defp from_gregorian_day(_), do: {:error, :out_of_range}

  @doc """
  Converts a lunar date to a native Gregorian date.

  Returns `{:error, :invalid_lunar_date}` for impossible fields, such as the
  30th of a short month or a leap month that does not exist in the given year.
  Dates outside the published interval return `{:error, :out_of_range}`.
  """
  @spec to_date(t()) :: {:ok, Date.t()} | {:error, error()}
  def to_date(%__MODULE__{year: year}) when is_integer(year) and year not in @lunar_years,
    do: {:error, :out_of_range}

  def to_date(%__MODULE__{year: year, month: month, day: day, leap_month: leap})
      when is_integer(year) and month in 1..12 and day in 1..30 and is_boolean(leap) do
    {_, months} = year_data(year)

    case List.keyfind(months, {month, leap}, 0) do
      {_, first, last} when first + day - 1 <= last ->
        {:ok, Date.from_gregorian_days(first + day - 1)}

      _ ->
        {:error, :invalid_lunar_date}
    end
  end

  def to_date(%__MODULE__{}), do: {:error, :invalid_lunar_date}

  defp year_data(year), do: Map.fetch!(@years, year)

  @doc "Returns the lunar year's stem and branch (干支), changing on Chinese New Year."
  @spec sexagenary_year(t()) :: String.t()
  def sexagenary_year(%__MODULE__{year: year}) do
    Enum.at(@stems, Integer.mod(year - 4, 10)) <> Enum.at(@branches, Integer.mod(year - 4, 12))
  end

  @doc "Returns the lunar year's Chinese zodiac animal in simplified Chinese."
  @spec zodiac(t()) :: String.t()
  def zodiac(%__MODULE__{year: year}), do: Enum.at(@animals, Integer.mod(year - 4, 12))

  @doc "Formats a lunar date in simplified Chinese, for example `甲辰年正月初一`."
  @spec format(t()) :: String.t()
  def format(%__MODULE__{} = lunar) do
    leap = if lunar.leap_month, do: "闰", else: ""
    month = Enum.fetch!(@month_names, lunar.month - 1)
    day = Enum.fetch!(@day_names, lunar.day - 1)
    "#{sexagenary_year(lunar)}年#{leap}#{month}#{day}"
  end
end
