defmodule Backplane.Admin.Components.HostAgentDetails do
  @moduledoc false

  use Backplane.Admin, :html

  attr(:host, :any, required: true)
  attr(:online, :boolean, required: true)
  attr(:active, :string, required: true)
  slot(:inner_block, required: true)

  def host_agent_details(assigns) do
    ~H"""
    <div>
      <div class="mb-6">
        <.link navigate={~p"/system/host-agents"} class="text-sm text-primary underline">
          {dgettext("navigation", "Host Agents")}
        </.link>
        <div class="mt-2 flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div class="min-w-0 wrap-anywhere">
            <h1 class="text-2xl font-bold">{@host.name}</h1>
            <p class="mt-1 font-mono text-xs text-on-surface-variant">{@host.id}</p>
          </div>
          <.dm_badge variant={if @online, do: "success", else: "neutral"} size="sm">
            {if @online, do: dgettext("admin", "Online"), else: dgettext("admin", "Offline")}
          </.dm_badge>
        </div>
      </div>

      <div id="host-agent-detail-layout" class="grid gap-5 lg:grid-cols-[11rem_minmax(0,1fr)] lg:items-start">
        <nav id="host-agent-menu" aria-label={dgettext("navigation", "Host Agent sections")} class="divide-y divide-outline-variant border border-outline-variant bg-surface-container-low p-2">
          <ul :for={{group, sections} <- section_groups()} id={"host-agent-menu-#{group}"} class="grid grid-cols-2 gap-0.5 py-1.5 first:pt-0 last:pb-0 lg:grid-cols-1">
            <li :for={{section, label, icon} <- sections} class="min-w-0">
              <.link
                {navigation(@host.id, @active, section)}
                id={"agent-tab-#{section}"}
                aria-current={if section == @active, do: "page"}
                class={[
                  "flex min-h-10 items-center gap-2 px-2.5 py-2 text-sm font-medium",
                  section == @active && "bg-primary text-primary-content",
                  section != @active && "text-on-surface-variant hover:bg-surface-container-high"
                ]}
              >
                <.dm_icon name={icon} class="size-4 shrink-0" />
                <span class="wrap-anywhere">{label}</span>
              </.link>
            </li>
          </ul>
        </nav>

        <div id="host-agent-panel" class="min-w-0 space-y-6">{render_slot(@inner_block)}</div>
      </div>
    </div>
    """
  end

  defp section_groups do
    [
      {"overview", [{"overview", dgettext("admin", "Overview"), "ui:dashboard"}]},
      {"configuration",
       [
         {"auth", dgettext("user", "Auth"), "ui:shield-key"},
         {"config", dgettext("admin", "Config"), "ui:settings"},
         {"status", dgettext("common", "Status"), "ui:activity"}
       ]},
      {"capabilities",
       [
         {"plugin", dgettext("navigation", "Memory"), "ui:brain"},
         {"mcp", dgettext("admin", "MCP"), "ui:connection"},
         {"skills", dgettext("navigation", "Skills"), "ui:bolt"}
       ]},
      {"services", [{"services", dgettext("admin", "API Services"), "ui:connection"}]},
      {"danger", [{"danger", dgettext("admin", "Danger"), "ui:warning-triangle"}]}
    ]
  end

  defp navigation(id, active, section) do
    path = ~p"/system/host-agents/#{id}/#{section}"

    if active != section and "services" in [active, section],
      do: %{navigate: path},
      else: %{patch: path}
  end
end
