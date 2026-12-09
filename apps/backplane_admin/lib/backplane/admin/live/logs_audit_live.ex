defmodule Backplane.Admin.LogsAuditLive do
  use Backplane.Admin, :live_view
  import Backplane.Admin.Components.Pagination, only: [pagination: 1]
  import Backplane.Admin.LogsComponents
  alias Backplane.Admin.Audit

  @grid_fields ~w(action target_type target_id)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       current_path: "/system/logs/audit",
       records: [],
       filters: %{},
       page: 1,
       page_size: page_size(),
       total: 0
     )}
  end

  @impl true
  def handle_params(params, uri, socket) do
    socket = assign(socket, :pagination_refresh, JS.patch(uri, replace: true))

    case parse_time_range(params) do
      {:ok, time} ->
        load_index(socket, params, time)

      :error ->
        {:noreply, socket |> assign(records: [], page: 1, total: 0) |> invalid_log_range()}
    end
  end

  defp load_index(socket, params, time) do
    filters =
      Map.merge(time, Map.new([:action, :target_type, :target_id], &{&1, params[to_string(&1)]}))

    total = Audit.count(filters)
    {page, page_size, offset} = log_page(params, total)

    {:noreply,
     assign(socket,
       filters: filters,
       records: Audit.list(filters, limit: page_size, offset: offset),
       page: page,
       page_size: page_size,
       total: total
     )}
  end

  @impl true
  def handle_event("grid_filter_logs", params, socket) do
    {:noreply, patch_grid_filters(socket, params, @grid_fields)}
  end

  def handle_event("audit-page", params, socket) do
    {:noreply, patch_log_page(socket, params)}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :grid_fields, @grid_fields)

    ~H"""
    <div>
      <h1 class="mb-4 text-2xl font-bold">{dgettext("admin", "Audit Logs")}</h1>
      <.admin_data_grid id="admin-audit-table" data={@records} hover zebra pagination={false} filter_values={log_grid_filter_values(@filters, @grid_fields)}>
        <:col :let={row} label={dgettext("admin", "Actor")}>{row.actor}</:col>
        <:col :let={row} label={dgettext("admin", "Source")}>{row.source}</:col>
        <:col :let={row} label={dgettext("admin", "Action")} filter_field="action">{row.action}</:col>
        <:col :let={row} label={dgettext("admin", "Target type")} filter_field="target_type">{row.target_type}</:col>
        <:col :let={row} label={dgettext("admin", "Target ID")} filter_field="target_id">{row.target_id || "-"}</:col>
        <:col :let={row} label={dgettext("admin", "Recorded")} filter_label={dgettext("admin", "Time range (UTC)")} filter_field="time_range" value_type="timestamp" filter_operators={["range"]}>
          <span data-grid-value={grid_timestamp(row.inserted_at)}><.local_time id={"audit-log-time-#{row.id}"} datetime={row.inserted_at} format="short" /></span>
        </:col>
      </.admin_data_grid>
      <.pagination refresh_event={@pagination_refresh} id="audit-log-pagination" page={@page} page_size={@page_size} total={@total} event="audit-page" />
    </div>
    """
  end
end
