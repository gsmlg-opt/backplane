defmodule Backplane.Admin.PluginTablePage do
  @moduledoc false

  @page_size 25

  def page(items, requested) do
    pages = max(1, ceil(length(items) / @page_size))
    page = requested |> number() |> max(1) |> min(pages)
    %{rows: Enum.slice(items, (page - 1) * @page_size, @page_size), page: page, pages: pages}
  end

  defp number(n) when is_integer(n), do: n

  defp number(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> 1
    end
  end

  defp number(_), do: 1
end
