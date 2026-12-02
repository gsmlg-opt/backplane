defmodule Backplane.Admin.PluginTablePage do
  @moduledoc false

  alias Backplane.Admin.Components.Pagination

  @page_size 20

  def page(items, request \\ %{}) do
    size = size(request)
    total = length(items)
    page = Pagination.page(request[:page], total, size)

    %{rows: Enum.slice(items, (page - 1) * size, size), page: page, page_size: size, total: total}
  end

  def request(current, %{"page_size" => value}) do
    current_size = size(current)
    page_size = Pagination.page_size(value, current_size)
    page = if page_size == current_size, do: Map.get(current, :page, 1), else: 1
    %{page: page, page_size: page_size}
  end

  def request(current, %{"current" => page}), do: %{page: page, page_size: size(current)}
  def request(current, _params), do: Map.take(current, [:page, :page_size])

  defp size(request), do: Map.get(request, :page_size, @page_size)
end
