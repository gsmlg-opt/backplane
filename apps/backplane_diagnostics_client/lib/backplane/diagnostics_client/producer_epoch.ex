defmodule Backplane.DiagnosticsClient.ProducerEpoch do
  @moduledoc "Opaque v1 producer epochs with an ordered counter within each producer incarnation."

  @max 9_007_199_254_740_991
  @format ~r/\Abp1-([A-Za-z0-9_-]{22})\.([1-9][0-9]{0,15})\z/

  def first do
    family = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    "bp1-#{family}.1"
  end

  def next(epoch) do
    case parse(epoch) do
      {family, n} when n < @max -> "bp1-#{family}.#{n + 1}"
      _ -> first()
    end
  end

  def parse(epoch) when is_binary(epoch) do
    with [family, counter] <- Regex.run(@format, epoch, capture: :all_but_first),
         n when n <= @max <- String.to_integer(counter) do
      {family, n}
    else
      _ -> nil
    end
  end

  def parse(_), do: nil
end
