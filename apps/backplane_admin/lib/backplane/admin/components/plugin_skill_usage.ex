defmodule Backplane.Admin.Components.PluginSkillUsage do
  @moduledoc "Show packaged copies of a Skill separately from its current direct deployments."
  use Backplane.Admin, :live_component
  alias Backplane.Admin.Components.Pagination
  alias Backplane.Admin.PluginTablePage
  alias Backplane.Plugins.SkillUsage

  @impl true
  def update(%{skill: skill} = assigns, socket) do
    if socket.assigns[:skill] == skill do
      {:ok, assign(socket, assigns)}
    else
      {:ok, socket |> assign(assigns) |> load(nil, %{page: 1, page_size: 20})}
    end
  end

  @impl true
  def handle_event("revision", %{"revision" => revision}, socket) do
    revision = if revision in socket.assigns.revisions, do: revision
    {:noreply, load(socket, revision, %{page: 1, page_size: socket.assigns.usage.page_size})}
  end

  def handle_event("usage-page", params, socket) do
    request = PluginTablePage.request(socket.assigns.usage, params)
    {:noreply, load(socket, socket.assigns.revision, request)}
  end

  defp load(socket, revision, request) do
    skill = socket.assigns.skill
    page = Pagination.page(request.page, 2_147_483_647, request.page_size)
    usage = SkillUsage.page(skill.id, revision, page: page, page_size: request.page_size)

    assign(socket,
      usage: usage,
      direct_hosts: SkillUsage.direct_hosts(skill),
      revisions: SkillUsage.revisions(skill.id),
      revision: revision
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section class="min-w-0 space-y-3" id={@id}>
      <h2 class="font-semibold">{dgettext("admin", "Skill usage")}</h2>
      <details class="min-w-0 space-y-2 text-sm">
        <summary class="cursor-pointer">
          {dgettext("admin", "Direct host selections (%{count} desired)", count: length(@direct_hosts))}
        </summary>
        <p class="break-all text-on-surface-variant">
          {dgettext("admin", "Direct selections follow the current revision. Actual installations are unknown.")}
          <code>{@skill.current_revision}</code>
        </p>
        <ul class="max-h-40 overflow-auto">
          <li :for={host <- @direct_hosts} class="break-all">{host.name}</li>
        </ul>
      </details>
      <div class="min-w-0 space-y-2">
        <h3 class="font-medium">{dgettext("admin", "Packaged copies")}</h3>
        <.form for={%{}} id="skill-usage-filter" phx-target={@myself} phx-change="revision" phx-submit="revision">
          <.dm_select name="revision" id="skill-usage-revision" label={dgettext("admin", "Packaged revision")}
            value={@revision || ""} select_class="w-full min-w-0 max-w-full"
            options={[{"", dgettext("admin", "All revisions")} | Enum.map(@revisions, &{&1, &1})]} />
        </.form>
        <p class="text-sm" role="status">
          {dngettext("admin", "%{count} plugin", "%{count} plugins", @usage.plugins)} ·
          {dngettext("admin", "%{count} release", "%{count} releases", @usage.releases)} ·
          {dngettext("admin", "%{count} build", "%{count} builds", @usage.builds)}
        </p>
        <p class="text-sm text-on-surface-variant">
          {dgettext("admin", "Only verified copies are listed. Coverage of older packages and downloads without reports is unknown.")}
        </p>
        <p :if={@usage.total == 0} class="text-sm">{if @revision, do: dgettext("admin", "No verified copies match this revision."), else: dgettext("admin", "No verified packaged copies.")}</p>
        <.admin_data_grid :if={@usage.total > 0} id="skill-builds-grid" data={@usage.rows} server_page>
          <:col :let={item} label={dgettext("admin", "Plugin")} pin="left">
            <.dm_link navigate={~p"/plugins/#{item.plugin_id}?#{[release_id: item.release_id]}"}>{item.identity}</.dm_link>
          </:col>
          <:col :let={item} label={dgettext("admin", "Version")}>{item.version || dgettext("admin", "Unversioned")}</:col>
          <:col :let={item} label={dgettext("admin", "Revision")}><code>{item.revision}</code></:col>
          <:col :let={item} label={dgettext("admin", "Package path")}><code>{item.path}</code></:col>
          <:col :let={item} label={dgettext("admin", "Build")}><code>{item.build_id}</code></:col>
          <:col :let={item} label={dgettext("admin", "Marketplaces")}>
            <div :for={market <- item.markets}>{market.slug} · {market_status(market.state)}</div>
            <span :if={item.markets == []}>—</span>
          </:col>
          <:col :let={item} label={dgettext("admin", "Managed targets")}>
            <div :for={install <- item.installations}>
              {install.target}
              <span :if={install.desired_release_id == item.release_id}> · {if install.enabled, do: dgettext("admin", "Desired"), else: dgettext("admin", "Disable requested")}</span>
              <span :if={install.actual_release_id == item.release_id}> · {actual_status(install.actual_enabled)}</span>
            </div>
            <span :if={item.installations == []}>—</span>
          </:col>
        </.admin_data_grid>
        <Pagination.pagination id="skill-usage-pagination" page={@usage.page} page_size={@usage.page_size} total={@usage.total} event="usage-page" target={@myself} />
      </div>
    </section>
    """
  end

  defp market_status(:active), do: dgettext("admin", "Active")
  defp market_status(:standby), do: dgettext("admin", "Standby")
  defp market_status(:disabled), do: dgettext("admin", "Disabled")
  defp actual_status(true), do: dgettext("admin", "Reported enabled")
  defp actual_status(false), do: dgettext("admin", "Reported disabled")
  defp actual_status(_), do: dgettext("admin", "Reported state unknown")
end
