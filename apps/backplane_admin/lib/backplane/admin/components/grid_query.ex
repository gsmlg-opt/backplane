defmodule Backplane.Admin.Components.GridQuery do
  @moduledoc false

  def enum_values(value) do
    value
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  def filters(params, text_fields, enum_fields) do
    text =
      params
      |> Map.take(text_fields)
      |> Map.filter(fn {_key, value} -> is_binary(value) and value != "" end)

    for key <- enum_fields, values = enum_values(params[key]), values != [], into: text do
      {key, if(is_binary(params[key]), do: hd(values), else: values)}
    end
  end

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
