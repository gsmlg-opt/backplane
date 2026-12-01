defmodule Backplane.Admin.Components.GridQuery do
  @moduledoc false

  def sorting(rules, fields) when is_list(rules) do
    rules
    |> Enum.filter(fn
      %{"columnId" => field, "direction" => direction} ->
        field in fields and direction in ["asc", "desc"]

      _ ->
        false
    end)
    |> Enum.uniq_by(& &1["columnId"])
    |> Enum.map(&Map.take(&1, ["columnId", "direction"]))
  end

  def sorting(_, _), do: []
end
