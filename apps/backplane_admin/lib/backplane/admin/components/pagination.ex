defmodule Backplane.Admin.Components.Pagination do
  @moduledoc "Duskmoon pagination for admin lists paged by LiveView."

  use Backplane.Admin, :html

  alias Phoenix.LiveView.JS

  @page_sizes [10, 20, 50, 100, 200, 500, 1000]

  def page_sizes, do: @page_sizes

  attr(:id, :string, required: true)
  attr(:page, :integer, required: true)
  attr(:page_size, :integer, required: true)
  attr(:total, :integer, required: true)
  attr(:selected_count, :integer, default: 0)
  attr(:outside_page_count, :integer, default: nil)
  attr(:target, :any, default: nil)
  attr(:event, :string, default: "page")
  attr(:refresh_event, :any, default: nil)
  attr(:refresh_disabled, :boolean, default: false)

  def pagination(assigns) do
    first = if assigns.total > 0, do: (assigns.page - 1) * assigns.page_size + 1, else: 0
    last = min(assigns.page * assigns.page_size, assigns.total)
    assigns = assign(assigns, first: first, last: last, page_sizes: @page_sizes)

    ~H"""
    <div class="w-full min-w-0" data-admin-pagination-slot>
      <div id={@id <> "-bar"} class="admin-pagination">
        <div class="admin-pagination-summary">
          <output id={@id <> "-range"} class="admin-pagination-range">
            {"#{@first}–#{@last}/#{@total}"}
          </output>
          <span aria-hidden="true">·</span>
          <output id={@id <> "-selected"} class="admin-pagination-selected">
            {dgettext("admin", "%{count} selected", count: @selected_count)}
            <span :if={!is_nil(@outside_page_count)} class="block text-xs">
              {dgettext("admin", "%{count} outside this page", count: @outside_page_count)}
            </span>
          </output>
        </div>
        <.dm_tooltip :let={attrs} id={@id <> "-refresh-tip"} content={dgettext("common", "Refresh")} position="top">
          <.dm_btn
            {attrs}
            id={@id <> "-refresh"}
            class="admin-pagination-refresh"
            type="button"
            size="xs"
            variant="outline"
            aria-label={dgettext("common", "Refresh")}
            phx-click={@refresh_event || @event}
            phx-target={@target}
            phx-value-current={@page}
            phx-value-refresh="true"
            disabled={@refresh_disabled}
          >
            <.dm_icon name="action.refresh" class="size-4" aria-hidden="true" />
          </.dm_btn>
        </.dm_tooltip>
        <.dm_pagination
          id={@id}
          page_num={@page}
          page_size={@page_size}
          total={@total}
          show_size_changer
          page_size_options={@page_sizes}
          show_page_jumper
          phx-target={@target}
          update_event={if @target, do: JS.push(@event, target: @target), else: @event}
          page_size_event={@event}
          page_size_label={dgettext("common", "Page size")}
          jump_to_page_label={dgettext("common", "Jump to page")}
          pagination_label={dgettext("common", "Pagination")}
          prev_page_label={dgettext("common", "Previous page")}
          next_page_label={dgettext("common", "Next page")}
          page_button_label={dgettext("common", "Page %{page}", page: "{page}")}
          el_size="xs"
          class="admin-pagination-controls"
        />
      </div>
    </div>
    """
  end

  def pages(total, size), do: max(1, div(total + size - 1, size))

  def page(value, total, size, default \\ 1) do
    value |> integer(default) |> max(1) |> min(pages(total, size))
  end

  def page_size(value, default) do
    size = integer(value, default)
    if size in @page_sizes, do: size, else: default
  end

  defp integer(value, _default) when is_integer(value), do: value

  defp integer(value, default) when is_binary(value) and byte_size(value) <= 19 do
    case Integer.parse(value) do
      {number, ""} -> number
      _ -> default
    end
  end

  defp integer(_, default), do: default
end
