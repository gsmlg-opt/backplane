defmodule Backplane.Admin.MemoryEventsLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.Pagination, only: [pagination: 1]
  import Backplane.Admin.MemoryComponents, only: [memory_blank_state: 1, memory_page_header: 1]

  alias Backplane.Admin.Components.{GridQuery, Pagination}
  alias Backplane.Memory.AdminQueries

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       current_path: "/memory/events",
       events: [],
       filters: %{},
       page: 1,
       page_size: 20,
       total: 0
     )}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    if connected?(socket),
      do: {:noreply, load_events(socket)},
      else: {:noreply, socket}
  end

  @impl true
  def handle_event("refresh_grid", _params, socket), do: {:noreply, load_events(socket)}

  def handle_event("search", params, socket) do
    filters =
      GridQuery.filters(params, ~w(q host_id agent_id session_id integration), ~w(event_type))

    {:noreply, socket |> assign(filters: filters, page: 1) |> load_events()}
  end

  def handle_event("page", params, socket) do
    %{page: page, page_size: size, total: total} = socket.assigns
    requested = Pagination.page_size(params["page_size"], size)

    page =
      if requested == size, do: Pagination.page(params["current"], total, size, page), else: 1

    {:noreply, socket |> assign(page: page, page_size: requested) |> load_events()}
  end

  defp load_events(socket) do
    %{filters: filters, page: page, page_size: size} = socket.assigns
    result = AdminQueries.events_page(filters, page, size)
    assign(socket, events: result.rows, page: result.page, total: result.total)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="memory-page">
      <.memory_page_header title={dgettext("navigation", "Events")} subtitle={dgettext("admin", "Captured event history")} />
      <.memory_blank_state
        :if={@events == [] and @filters == %{}}
        id="memory-events-empty"
        title={dgettext("admin", "No events")}
        description={dgettext("admin", "No events have been captured yet.")}
      />
      <div :if={@events != [] or @filters != %{}} class="min-w-0 w-full overflow-x-auto">
        <.admin_data_grid id="memory-events-table" data={@events} hover zebra server_page show_empty keyword_field="q" filter_event="search" filter_values={@filters}>
          <:col :let={e} filter_field="event_type" label={dgettext("common", "Type")} filter_options={enum_options(Backplane.Memory.Events.Types.accepted_types())}>{e.event_type}</:col>
          <:col :let={e} filter_field="host_id" label={dgettext("admin", "Host")}>{e.host_id}</:col>
          <:col :let={e} filter_field="agent_id" label={dgettext("admin", "Agent")}>{e.agent_id}</:col>
          <:col :let={e} filter_field="integration" label={dgettext("admin", "Integration")}>{e.integration}</:col>
          <:col :let={e} filter_field="session_id" label={dgettext("admin", "Session")}><span class="break-all">{e.session_id}</span></:col>
          <:col :let={e} label={dgettext("admin", "Time")}><.local_time id={"memory-event-#{e.id}"} datetime={e.occurred_at} format="short" /></:col>
        </.admin_data_grid>
      </div>
      <.pagination id="memory-events-pagination" page={@page} page_size={@page_size} total={@total} />
    </div>
    """
  end
end
