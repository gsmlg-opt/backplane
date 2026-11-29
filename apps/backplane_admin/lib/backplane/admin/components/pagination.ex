defmodule Backplane.Admin.Components.Pagination do
  @moduledoc "Shared numbered navigation for admin lists with a known page count."

  use Backplane.Admin, :html

  attr(:id, :string, required: true)
  attr(:page, :integer, required: true)
  attr(:pages, :integer, required: true)
  attr(:target, :any, default: nil)
  attr(:event, :string, default: "page")

  def pagination(assigns) do
    ~H"""
    <nav :if={@pages > 1} id={@id} aria-label={dgettext("common", "Pagination")}>
      <ul class="pagination pagination-responsive">
        <li id={"#{@id}-previous"}>
          <button
            type="button"
            class="pagination-prev"
            disabled={@page == 1}
            phx-click={@event}
            phx-target={@target}
            phx-value-page={@page - 1}
          >
            {dgettext("common", "Previous")}
          </button>
        </li>
        <li
          :for={page <- page_range(@page, @pages)}
          id={if page != :gap, do: "#{@id}-page-#{page}"}
          aria-hidden={if page == :gap, do: "true"}
        >
          <span :if={page == :gap} class="pagination-ellipsis"></span>
          <button
            :if={page != :gap}
            type="button"
            class="pagination-item"
            aria-current={if page == @page, do: "page"}
            aria-label={dgettext("common", "Page %{page}", page: page)}
            phx-click={@event}
            phx-target={@target}
            phx-value-page={page}
          >
            {page}
          </button>
        </li>
        <li id={"#{@id}-next"}>
          <button
            type="button"
            class="pagination-next"
            disabled={@page == @pages}
            phx-click={@event}
            phx-target={@target}
            phx-value-page={@page + 1}
          >
            {dgettext("common", "Next")}
          </button>
        </li>
      </ul>
    </nav>
    """
  end

  defp page_range(_page, pages) when pages <= 7, do: 1..pages

  defp page_range(page, pages) do
    first = max(2, page - 2)
    last = min(pages - 1, page + 2)

    [1] ++ gap(2, first - 1) ++ Enum.to_list(first..last) ++ gap(last + 1, pages - 1) ++ [pages]
  end

  defp gap(first, last) when first > last, do: []
  defp gap(page, page), do: [page]
  defp gap(_first, _last), do: [:gap]
end
