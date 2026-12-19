defmodule Backplane.Admin.SourceHistoryLive do
  @moduledoc "Read-only, typed view across the two independently managed source domains."
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.Pagination, only: [pagination: 1]
  alias Backplane.Admin.PluginTablePage
  alias Backplane.Plugins
  alias Backplane.Skills.SkillSources

  @impl true
  def handle_params(params, _, socket) do
    {path, default} =
      case socket.assigns.live_action do
        :skills -> {"/skills/upstream", "skill"}
        :plugins -> {"/plugins/upstreams", "plugin"}
      end

    filter = if params["type"] in ~w(all skill plugin), do: params["type"], else: default
    socket = assign(socket, current_path: path, filter: filter, page: %{}, history: nil)
    {:noreply, load(socket)}
  end

  @impl true
  def handle_event("page", params, socket) do
    request = PluginTablePage.request(socket.assigns.page, params)

    {:noreply,
     assign(socket, page: PluginTablePage.page(socket.assigns.rows, request), history: nil)}
  end

  def handle_event("refresh", _, socket), do: {:noreply, load(socket)}

  def handle_event("history", %{"key" => key}, socket) do
    row = Enum.find(socket.assigns.page.rows, &(&1.key == key))
    history = if row, do: %{name: row.name, runs: runs(row)}
    {:noreply, assign(socket, history: history)}
  end

  defp load(socket) do
    filter = socket.assigns.filter
    skills = if filter == "plugin", do: [], else: Enum.map(SkillSources.list(), &skill/1)
    plugins = if filter == "skill", do: [], else: Enum.map(Plugins.list_sources(), &plugin/1)
    rows = Enum.sort_by(skills ++ plugins, &{String.downcase(&1.name), &1.key})

    assign(socket,
      rows: rows,
      page: PluginTablePage.page(rows, socket.assigns.page),
      history: nil
    )
  end

  defp skill(s) do
    meta = s.sync_metadata

    running =
      is_integer(meta["lease_until"]) and meta["lease_until"] > System.system_time(:second)

    status =
      cond do
        s.source_type != "github" -> dgettext("admin", "Unsupported source")
        running -> dgettext("admin", "Running")
        true -> s.last_sync_status || "—"
      end

    %{
      key: "skill-" <> s.id,
      id: s.id,
      type: :skill,
      name: s.name,
      paused: !s.enabled,
      status: status,
      errors: meta["last_error_count"],
      schedule: dgettext("admin", "Manual"),
      success:
        meta["last_success_at"] || if(s.last_sync_status == "success", do: s.last_synced_at),
      distribution: dgettext("admin", "Per skill"),
      path: ~p"/skills/upstream/#{s.id}/edit"
    }
  end

  defp plugin(s) do
    next = if s.last_attempt_at, do: DateTime.add(s.last_attempt_at, s.interval_seconds)
    due = [next, s.next_retry_at] |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> nil end)

    %{
      key: "plugin-" <> s.id,
      id: s.id,
      type: :plugin,
      name: s.name,
      paused: s.sync_paused,
      status: s.status,
      errors: length(s.diagnostics || []),
      schedule: if(s.enabled, do: format_time(due), else: "—"),
      success: s.last_success_at,
      distribution:
        if(s.enabled, do: dgettext("admin", "Per plugin"), else: dgettext("common", "Disabled")),
      path: ~p"/plugins/upstreams?#{[source_id: s.id]}" <> "#plugin-source-#{s.id}"
    }
  end

  defp runs(%{type: :plugin, id: id}) do
    Enum.map(Plugins.Sync.Run.history(id), fn run ->
      %{
        started: run.started_at,
        finished: run.finished_at,
        status: run.status,
        note: run.reason || run.trigger
      }
    end)
  end

  defp runs(%{type: :skill, id: id}) do
    case SkillSources.get(id) do
      {:ok, %{sync_metadata: meta}} ->
        active =
          if meta["started_at"] do
            status =
              if meta["lease_until"] > System.system_time(:second),
                do: dgettext("admin", "Running"),
                else: dgettext("admin", "Expired")

            [%{"started_at" => meta["started_at"], "status" => status}]
          else
            []
          end

        for run <- active ++ (meta["history"] || []) do
          %{
            started: run["started_at"],
            finished: run["finished_at"],
            status: run["status"],
            note:
              if(run["errors"],
                do: dgettext("admin", "%{count} failed", count: run["errors"]),
                else: "—"
              )
          }
        end

      _ ->
        []
    end
  end

  defp format_time(nil), do: "—"
  defp format_time(t) when is_integer(t), do: format_time(DateTime.from_unix!(t))
  defp format_time(t), do: Calendar.strftime(t, "%Y-%m-%d %H:%M UTC")

  @impl true
  def render(assigns) do
    ~H"""
    <section id="source-history" class="min-w-0 space-y-4">
      <header class="flex flex-wrap items-center justify-between gap-2">
        <h1 class="text-2xl font-bold">{dgettext("admin", "Sources and sync history")}</h1>
        <.dm_btn type="button" variant="outline" phx-click="refresh">{dgettext("common", "Refresh")}</.dm_btn>
      </header>
      <nav class="flex flex-wrap gap-2" aria-label={dgettext("admin", "Source type")}>
        <.link :for={{key, label} <- [{"all", dgettext("common", "All")}, {"skill", dgettext("navigation", "Skills")}, {"plugin", dgettext("navigation", "Plugins")}]}
          id={"source-filter-#{key}"} patch={@current_path <> "/history?type=" <> key} aria-current={if @filter == key, do: "page"}
          class={["link", @filter == key && "font-semibold"]}>{label}</.link>
      </nav>
      <p class="text-sm text-on-surface-variant">{dgettext("admin", "Pausing sync leaves published versions available. Next eligibility depends on scheduler settings.")}</p>
      <p :if={@page.total == 0}>{dgettext("admin", "No configured sources for this filter.")}</p>
      <div :if={@page.total > 0} class="overflow-x-auto">
        <.admin_data_grid id="history-grid" data={@page.rows} pagination={false} compact hover zebra>
          <:col :let={row} label={dgettext("admin", "Source")}>
            <.link navigate={row.path} class="link break-all">{row.name}</.link>
            <span>{if row.type == :skill, do: dgettext("admin", "Skill"), else: dgettext("admin", "Plugin")}</span>
          </:col>
          <:col :let={row} label={dgettext("admin", "Sync")}>
            {row.status}
            <.dm_badge :if={row.paused} variant="neutral" soft>{dgettext("admin", "Paused")}</.dm_badge>
            <span :if={is_integer(row.errors) and row.errors > 0}>{dgettext("admin", "%{count} issues", count: row.errors)}</span>
          </:col>
          <:col :let={row} label={dgettext("admin", "Distribution")}>{row.distribution}</:col>
          <:col :let={row} label={dgettext("admin", "Last success")}>{format_time(row.success)}</:col>
          <:col :let={row} label={dgettext("admin", "Next eligible")}>{if row.paused, do: "—", else: row.schedule}</:col>
          <:col :let={row} label={dgettext("admin", "History")}>
            <.dm_btn id={"history-#{row.key}"} type="button" size="xs" variant="outline" phx-click="history" phx-value-key={row.key}>{dgettext("admin", "Recent runs")}</.dm_btn>
          </:col>
        </.admin_data_grid>
      </div>
      <.pagination id="history-pagination" event="page" page={@page.page} page_size={@page.page_size} total={@page.total} />
      <section :if={@history} id="source-runs" class="space-y-2" aria-live="polite">
        <h2 class="font-semibold break-all">{@history.name}</h2>
        <p :if={@history.runs == []}>{dgettext("admin", "No recorded sync attempts.")}</p>
        <ul class="space-y-1 text-sm">
          <li :for={run <- @history.runs} class="break-words">{format_time(run.started)} → {format_time(run.finished)} · {run.status} · {run.note}</li>
        </ul>
      </section>
    </section>
    """
  end
end
