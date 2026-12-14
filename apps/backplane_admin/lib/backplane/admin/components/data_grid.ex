defmodule Backplane.Admin.Components.DataGrid do
  @moduledoc "Duskmoon Data Grid with LiveView-owned cells and a server-rendered table."
  use Phoenix.Component
  use Gettext, backend: Backplane.Admin.Gettext

  alias Backplane.Admin.Components.Pagination
  alias DuskmoonPhoenix.Component.DataDisplay.Table

  def enum_options(:enabled),
    do:
      enum_options([
        {true, dgettext("common", "Enabled")},
        {false, dgettext("common", "Disabled")}
      ])

  def enum_options(:active),
    do:
      enum_options([
        {true, dgettext("common", "Active")},
        {false, dgettext("common", "Inactive")}
      ])

  def enum_options(values) do
    Enum.map(values, fn
      {value, label} -> %{value: to_string(value), label: label}
      value -> %{value: to_string(value), label: to_string(value)}
    end)
  end

  def pagination_attrs(selected_count \\ 0) do
    %{
      "data-page-sizes" => JSON.encode!(Pagination.page_sizes()),
      "data-refresh-error" => dgettext("errors", "Refresh unavailable"),
      "data-selected-label" => dgettext("admin", "%{count} selected", count: selected_count)
    }
  end

  attr(:id, :string, required: true)
  attr(:class, :any, default: nil)
  attr(:data, :list, required: true)
  attr(:border, :boolean, default: false)
  attr(:zebra, :boolean, default: false)
  attr(:hover, :boolean, default: false)
  attr(:compact, :boolean, default: true)
  attr(:server_page, :boolean, default: false)
  attr(:pagination, :boolean, default: true)
  attr(:selected_count, :integer, default: 0)
  attr(:show_empty, :boolean, default: false)
  attr(:filter_values, :map, default: %{})
  attr(:filter_event, :string, default: "grid_filter_logs")
  attr(:filter_target, :any, default: nil)
  attr(:keyword_field, :string, default: nil)
  attr(:rest, :global)

  slot(:toolbar)

  slot :caption do
    attr(:id, :any)
    attr(:class, :any)
  end

  slot :col, required: true do
    attr(:id, :string)
    attr(:pin, :string, values: ~w(left right))
    attr(:width, :integer)
    attr(:sort, :map)
    attr(:label, :string)
    attr(:header, :any)
    attr(:label_class, :any)
    attr(:class, :any)
    attr(:filter_field, :string)
    attr(:filter_options, :list)
    attr(:filter_operators, :list)
    attr(:filter_label, :string)
    attr(:value_type, :string)
    attr(:hidden, :boolean)
  end

  def admin_data_grid(assigns) do
    table =
      assigns
      |> Map.drop([
        :toolbar,
        :server_page,
        :pagination,
        :selected_count,
        :show_empty,
        :filter_values,
        :filter_event,
        :filter_target,
        :keyword_field
      ])
      |> Map.merge(%{
        class: ["table-font-13", assigns.class],
        stream: false,
        expand: [],
        __changed__: nil
      })

    columns =
      Enum.map(
        assigns.col,
        &Map.take(&1, [
          :id,
          :pin,
          :width,
          :sort,
          :filter_field,
          :filter_options,
          :filter_operators,
          :filter_label,
          :value_type,
          :hidden,
          :label
        ])
      )

    assigns = assign(assigns, table: table, columns: columns)

    ~H"""
    <.enhance_data_grid
      id={@id <> "-grid"}
      compact={@compact}
      pagination={@pagination}
      selected_count={@selected_count}
      server_page={@server_page}
      show_empty={@show_empty}
      columns={@columns}
      filter_values={@filter_values}
      filter_event={@filter_event}
      filter_target={@filter_target}
      keyword_field={@keyword_field}
    >
      <:toolbar :if={@toolbar != []}>{render_slot(@toolbar)}</:toolbar>
      {Table.dm_table(@table)}
    </.enhance_data_grid>
    """
  end

  attr(:id, :string, required: true)
  attr(:class, :any, default: nil)
  attr(:compact, :boolean, default: true)
  attr(:server_page, :boolean, default: false)
  attr(:pagination, :boolean, default: true)
  attr(:selected_count, :integer, default: 0)
  attr(:show_empty, :boolean, default: false)
  attr(:columns, :list, default: [])
  attr(:filter_values, :map, default: %{})
  attr(:filter_event, :string, default: "grid_filter_logs")
  attr(:filter_target, :any, default: nil)
  attr(:keyword_field, :string, default: nil)
  slot(:toolbar)
  slot(:inner_block, required: true)

  def enhance_data_grid(assigns) do
    ~H"""
    <div
      id={@id}
      class={["min-w-0 w-full", @class]}
      phx-hook="AdminDataGrid"
      phx-target={@filter_target}
      data-density={if @compact, do: "compact", else: "default"}
      data-actions-label={dgettext("common", "Actions")}
      data-search-label={if @keyword_field, do: dgettext("common", "Search"), else: dgettext("admin", "Search loaded rows")}
      data-search-placeholder={dgettext("common", "Search")}
      data-server-page={to_string(@server_page)}
      data-pagination={to_string(@pagination and not @server_page)}
      {pagination_attrs(@selected_count)}
      data-show-empty={if @show_empty, do: "true"}
      data-columns={JSON.encode!(@columns)}
      data-filter-values={JSON.encode!(@filter_values)}
      data-filter-event={@filter_event}
      data-keyword-field={@keyword_field}
    >
      <div data-grid-source>
        <div :if={@toolbar != []} data-grid-toolbar class="mb-2 flex items-center justify-end gap-1">
          {render_slot(@toolbar)}
        </div>
        {render_slot(@inner_block)}
      </div>
      <div id={@id <> "-display"} data-grid-display phx-update="ignore" hidden></div>
    </div>
    """
  end
end
