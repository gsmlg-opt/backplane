defmodule Backplane.Admin.MemoryOverviewLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.MemoryComponents, only: [memory_page_header: 1]

  alias Backplane.Memory.{AdminQueries, Record}

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, current_path: "/memory", rows: [], health: nil)}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    {:noreply, if(connected?(socket), do: load(socket), else: socket)}
  end

  @impl true
  def handle_event("refresh_grid", _params, socket), do: {:noreply, load(socket)}

  defp load(socket) do
    rows =
      AdminQueries.record_counts()
      |> Enum.sort()
      |> Enum.map(fn {{kind, status}, n} -> {kind, status, n} end)

    assign(socket, rows: rows, health: AdminQueries.overview())
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="memory-page">
      <.memory_page_header title={dgettext("navigation", "Overview")} subtitle={dgettext("admin", "Capture, distillation and search across all hosts")}>
        <:actions>
          <.dm_btn id="memory-health-refresh" type="button" size="sm" variant="outline" phx-click="refresh_grid" phx-disable-with={dgettext("common", "Refreshing…")}>{dgettext("common", "Refresh")}</.dm_btn>
          <.dm_btn navigate={~p"/memory/config"} size="sm" variant="primary">{dgettext("navigation", "Config")}</.dm_btn>
        </:actions>
      </.memory_page_header>
      <div :if={@health} id="memory-health" class="space-y-5">
        <.dm_alert :if={!@health.enabled} id="memory-service-disabled" variant="warning" title={dgettext("admin", "Memory service disabled")}>
          {dgettext("admin", "Memory tools are not available to clients.")}
        </.dm_alert>
        <div class="grid gap-4 md:grid-cols-2 xl:grid-cols-4">
          <.dm_card id="memory-overview-records" variant="bordered" padding="md">
            <h2 class="text-sm text-on-surface-variant">{dgettext("admin", "Searchable records")}</h2>
            <p id="memory-searchable" class="text-2xl font-semibold">{@health.records.searchable}</p>
            <p id="memory-collectors" class="text-sm text-on-surface-variant">{dgettext("admin", "Excluded historical snapshots · %{count}", count: @health.records.collectors)}</p>
          </.dm_card>
          <.dm_card id="memory-overview-vectors" variant="bordered" padding="md">
            <h2 class="text-sm text-on-surface-variant">{dgettext("admin", "Compatible vectors")}</h2>
            <p id="memory-compatible-vectors" class="text-2xl font-semibold">{@health.records.compatible}</p>
            <p id="memory-pending-vectors" class="text-sm text-on-surface-variant">{dgettext("admin", "Missing or incompatible · %{count}", count: @health.records.pending)}</p>
          </.dm_card>
          <.dm_card id="memory-overview-events" variant="bordered" padding="md">
            <h2 class="text-sm text-on-surface-variant">{dgettext("admin", "Agent events (24h)")}</h2>
            <p id="memory-events-24h" class="text-2xl font-semibold">{@health.events.agents}</p>
            <p id="memory-snapshots-24h" class="text-sm text-on-surface-variant">{dgettext("admin", "Host snapshots (24h) · %{count}", count: @health.events.snapshots)}</p>
          </.dm_card>
          <.dm_card id="memory-overview-sessions" variant="bordered" padding="md">
            <h2 class="text-sm text-on-surface-variant">{dgettext("admin", "Open sessions")}</h2>
            <p id="memory-open-sessions" class="text-2xl font-semibold">{@health.sessions.open}</p>
            <p id="memory-session-gaps" class="text-sm text-on-surface-variant">{dgettext("admin", "Sessions with gaps · %{count}", count: @health.sessions.gaps)}</p>
          </.dm_card>
        </div>
        <div class="flex flex-wrap items-center justify-between gap-2 text-sm">
          <p id="memory-last-agent">{dgettext("admin", "Last agent event received")} ·
            <.local_time :if={@health.events.last_agent} id="memory-agent-time" datetime={@health.events.last_agent} />
            <span :if={!@health.events.last_agent}>{dgettext("admin", "Never")}</span>
          </p>
          <.link class="link link-primary" navigate={~p"/memory/events"}>{dgettext("navigation", "Events")}</.link>
        </div>
        <.dm_alert :if={@health.events.agents == 0} id="memory-capture-idle" variant="warning" title={dgettext("admin", "No agent events in the last 24 hours")}>
          {dgettext("admin", "Check agent activity and plugin reports. Host snapshots do not create long-term memories.")}
        </.dm_alert>

        <div class="grid gap-4 lg:grid-cols-2">
          <.dm_card variant="bordered" padding="md">
            <div class="space-y-3 text-sm">
              <div class="flex items-center justify-between gap-2">
                <h2 class="text-base font-semibold">{dgettext("admin", "Distillation")}</h2>
                <.link navigate={~p"/memory/sessions"} class="link link-primary">{dgettext("navigation", "Sessions")}</.link>
              </div>
              <p :if={@health.processing.name} id="memory-processing-route" class="wrap-anywhere">
                <code>{@health.processing.name}</code> · {String.capitalize(@health.processing.api)}
              </p>
              <.dm_alert :if={@health.processing.route == :unset} id="memory-llm-model-warning" variant="warning" title={dgettext("admin", "Distillation is off")}>
                {dgettext("admin", "Distillation is off: memory.llm_model is not configured.")}
              </.dm_alert>
              <.dm_alert :if={@health.processing.route == :unavailable} id="memory-processing-unavailable" variant="warning" title={dgettext("admin", "Processing route unavailable")}>
                {dgettext("admin", "Check the processing API and selected model in Config.")}
              </.dm_alert>
              <.requests id="memory-processing-requests" counts={@health.processing.requests} />
              <p id="memory-distillation-states">
                {dgettext("admin", "Pending %{pending} · Running %{running} · Completed %{completed}",
                  pending: Map.get(@health.distillation, "pending", 0),
                  running: Map.get(@health.distillation, "running", 0),
                  completed: Map.get(@health.distillation, "completed", 0))}
              </p>
              <p id="memory-distilled-records">{dgettext("admin", "Active records from distillation · %{count}", count: @health.records.distilled)}</p>
              <.dm_alert :if={@health.records.distilled == 0 and Map.get(@health.distillation, "completed", 0) > 0} id="memory-distill-empty" variant="warning" title={dgettext("admin", "No active records from completed sessions")}>
                {dgettext("admin", "A session can complete without producing a record. Review the captured inputs before retrying.")}
              </.dm_alert>
              <.dm_alert :if={@health.distillation["failed"]} id="memory-distill-failed" variant="error" title={dgettext("admin", "Distillation failed")}>
                {dngettext("admin", "%{count} session failed to distill. See the Sessions page.", "%{count} sessions failed to distill. See the Sessions page.", @health.distillation["failed"])}
              </.dm_alert>
              <.dm_alert :if={@health.distillation["blocked"]} id="memory-distill-blocked" variant="warning" title={dgettext("admin", "Distillation blocked")}>
                {dngettext("admin", "%{count} session is blocked from distilling. See the Sessions page.", "%{count} sessions are blocked from distilling. See the Sessions page.", @health.distillation["blocked"])}
              </.dm_alert>
              <.dm_alert :if={@health.sessions.missing > 0} id="memory-distill-missing" variant="warning" title={dgettext("admin", "Closed sessions without a distillation job · %{count}", count: @health.sessions.missing)}>
                {dgettext("admin", "Start a historical session manually from Sessions.")}
              </.dm_alert>
            </div>
          </.dm_card>
          <.dm_card variant="bordered" padding="md">
            <div class="space-y-3 text-sm">
              <div class="flex items-center justify-between gap-2">
                <h2 class="text-base font-semibold">{dgettext("admin", "Semantic search")}</h2>
                <.link navigate={~p"/llama/embedding"} class="link link-primary">{dgettext("admin", "Embedding routes")}</.link>
              </div>
              <p id="memory-embedding-route" class="wrap-anywhere">
                <code>{@health.embedding.name || dgettext("admin", "No model")}</code>
                <span :if={@health.embedding.dimensions}> · {dgettext("admin", "%{size} dimensions", size: @health.embedding.dimensions)}</span>
              </p>
              <.requests id="memory-embedding-requests" counts={@health.embedding.requests} />
              <p id="memory-embedding-circuit">{dgettext("admin", "Circuit breaker")} · {circuit_label(@health.embedding.circuit)}</p>
              <.dm_alert :if={!@health.embedding.routed or @health.embedding.circuit == :open or @health.records.compatible == 0}
                id="memory-text-search" variant="warning" title={dgettext("admin", "Full-text search only")}>
                {fallback_reason(@health.embedding)}
              </.dm_alert>
              <p :if={@health.embedding.routed && @health.records.pending > 0} class="text-on-surface-variant">
                {dgettext("admin", "Active records without compatible vectors are indexed in the background.")}
              </p>
            </div>
          </.dm_card>
        </div>
        <p class="text-sm text-on-surface-variant">{dgettext("admin", "Request counts use retained internal logs for the selected models. No logged requests does not confirm provider health.")}</p>
        <h2 class="memory-section-title">{dgettext("admin", "Records by kind and status, excluding host snapshots")}</h2>
        <p :if={@rows == []} id="memory-overview-no-records" class="text-sm text-on-surface-variant">{dgettext("admin", "No records yet.")}</p>
        <.admin_data_grid :if={@rows != []} id="memory-record-counts" data={@rows} zebra>
          <:col :let={{kind, _s, _n}} label={dgettext("admin", "Kind")} filter_options={enum_options(Record.kinds())}>{kind}</:col>
          <:col :let={{_k, status, _n}} label={dgettext("common", "Status")} filter_options={enum_options(Record.statuses())}>{status}</:col>
          <:col :let={{_k, _s, n}} label={dgettext("admin", "Count")}>{n}</:col>
        </.admin_data_grid>
      </div>
    </div>
    """
  end

  defp requests(assigns) do
    ~H"""
    <p id={@id} class={if @counts.failed > 0, do: "text-error", else: "text-on-surface-variant"}>
      {dgettext("admin", "Logged requests (24h) · %{total} total · %{failed} failed", total: @counts.total, failed: @counts.failed)}
    </p>
    """
  end

  defp circuit_label(:closed), do: dgettext("admin", "Closed")
  defp circuit_label(:open), do: dgettext("admin", "Open")
  defp circuit_label(:half_open), do: dgettext("admin", "Half-open")

  defp fallback_reason(%{name: nil}),
    do: dgettext("admin", "Select an embedding model in Config.")

  defp fallback_reason(%{routed: false}),
    do: dgettext("admin", "The selected model has no enabled embedding route.")

  defp fallback_reason(%{circuit: :open}),
    do: dgettext("admin", "Embedding calls are paused after repeated failures.")

  defp fallback_reason(_),
    do: dgettext("admin", "No compatible vectors are available for the selected model.")
end
