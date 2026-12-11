defmodule Backplane.Admin.MemoryEventsLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.MemoryComponents, only: [memory_blank_state: 1, memory_page_header: 1]

  alias Backplane.Memory.AdminQueries

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, current_path: "/memory/events", events: [])}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    if connected?(socket),
      do: {:noreply, load_events(socket)},
      else: {:noreply, socket}
  end

  @impl true
  def handle_event("refresh_grid", _params, socket), do: {:noreply, load_events(socket)}

  defp load_events(socket), do: assign(socket, events: AdminQueries.recent_events(100))

  @impl true
  def render(assigns) do
    ~H"""
    <div class="memory-page">
      <.memory_page_header title={dgettext("navigation", "Events")} subtitle={dgettext("admin", "Most recent captured events")} />
      <.memory_blank_state
        :if={@events == []}
        id="memory-events-empty"
        title={dgettext("admin", "No events")}
        description={dgettext("admin", "No events have been captured yet.")}
      />
      <div :if={@events != []} class="min-w-0 w-full overflow-x-auto">
        <.admin_data_grid id="memory-events-table" data={@events} hover zebra>
          <:col :let={e} label={dgettext("common", "Type")} filter_options={enum_options(Backplane.Memory.Events.Types.accepted_types())}>{e.event_type}</:col>
          <:col :let={e} label={dgettext("admin", "Host")}>{e.host_id}</:col>
          <:col :let={e} label={dgettext("admin", "Agent")}>{e.agent_id}</:col>
          <:col :let={e} label={dgettext("admin", "Integration")}>{e.integration}</:col>
          <:col :let={e} label={dgettext("admin", "Session")}><span class="break-all">{e.session_id}</span></:col>
          <:col :let={e} label={dgettext("admin", "Time")}><.local_time datetime={e.occurred_at} format="short" /></:col>
        </.admin_data_grid>
      </div>
    </div>
    """
  end
end
