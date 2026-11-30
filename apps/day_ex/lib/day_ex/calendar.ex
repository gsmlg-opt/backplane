defmodule DayEx.Calendar do
  @moduledoc """
  Calendar-time formatting and predicates based on the difference in civil dates.

  For two timezone-aware values, the reference instant is viewed in the target's
  time zone. If either value is naive, each retains its own wall date. The default
  reference is the current UTC instant.
  """

  @type category :: :last_week | :last_day | :same_day | :next_day | :next_week | :same_else
  @type formats :: %{optional(category()) => String.t() | (DayEx.t(), DayEx.t() -> String.t())}

  @doc """
  Formats a date relative to a reference using the target's locale.

  The date itself, yesterday and tomorrow have individual formats. Dates two
  through six days away use weekday formats. More distant dates use `:same_else`.
  Override individual categories with a DayEx format string or a function that
  receives the target and reference and returns the final text.
  A `nil` reference uses the current instant with the supplied formats.
  """
  @spec calendar(DayEx.t(), DayEx.t() | nil, formats()) :: String.t()
  def calendar(target, reference \\ DayEx.now(), formats \\ %{})
  def calendar(target, nil, formats), do: calendar(target, DayEx.now(), formats)

  def calendar(%DayEx{} = target, %DayEx{} = reference, formats) when is_map(formats) do
    reference = reference_in_zone(target, reference)
    category = category(date_diff(target, reference))
    format = Map.get_lazy(formats, category, fn -> locale_format(target.locale, category) end)

    case format do
      text when is_binary(text) -> DayEx.format(target, text)
      render when is_function(render, 2) -> render.(target, reference)
    end
  end

  @doc "Whether the target falls on the reference date."
  @spec today?(DayEx.t(), DayEx.t()) :: boolean()
  def today?(target, reference \\ DayEx.now()), do: day_offset(target, reference) == 0

  @doc "Whether the target falls on the day after the reference date."
  @spec tomorrow?(DayEx.t(), DayEx.t()) :: boolean()
  def tomorrow?(target, reference \\ DayEx.now()), do: day_offset(target, reference) == 1

  @doc "Whether the target falls on the day before the reference date."
  @spec yesterday?(DayEx.t(), DayEx.t()) :: boolean()
  def yesterday?(target, reference \\ DayEx.now()), do: day_offset(target, reference) == -1

  defp day_offset(target, reference), do: date_diff(target, reference_in_zone(target, reference))

  defp date_diff(target, reference),
    do: Date.diff(DayEx.to_date(target), DayEx.to_date(reference))

  defp reference_in_zone(
         %DayEx{datetime: %DateTime{time_zone: zone}},
         %DayEx{datetime: %DateTime{}} = ref
       ),
       do: DayEx.tz(ref, zone)

  defp reference_in_zone(_target, ref), do: ref

  defp category(offset) when offset in -6..-2, do: :last_week
  defp category(-1), do: :last_day
  defp category(0), do: :same_day
  defp category(1), do: :next_day
  defp category(offset) when offset in 2..6, do: :next_week
  defp category(_offset), do: :same_else

  defp locale_format(locale, category) do
    module = DayEx.Locale.get(locale)
    formats = if function_exported?(module, :calendar, 0), do: module.calendar(), else: %{}

    Map.get_lazy(formats, category, fn -> Map.fetch!(DayEx.Locale.En.calendar(), category) end)
  end
end
