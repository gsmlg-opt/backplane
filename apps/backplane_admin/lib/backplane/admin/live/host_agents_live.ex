defmodule Backplane.Admin.HostAgentsLive do
  use Backplane.Admin, :live_view

  alias Backplane.Skills.{AgentManage, AgentMcpServers, AgentPlugins, DesiredState, Host, Hosts}

  @tab_ids ["overview", "auth", "config", "skills", "plugin", "desired", "sync", "danger"]
  @default_tab "overview"
  @memory_plugin_rows [
    %{
      "plugin" => "memory",
      "name" => "Backplane Memory",
      "runtime" => "claude_code",
      "target_path" => "~/.local/share/backplane/plugins/claude"
    },
    %{
      "plugin" => "memory",
      "name" => "Backplane Memory",
      "runtime" => "codex",
      "target_path" => "~/.local/share/backplane/plugins/codex"
    },
    %{
      "plugin" => "memory",
      "name" => "Backplane Memory",
      "runtime" => "cursor",
      "target_path" => "~/.cursor/hooks.json + ~/.cursor/mcp.json"
    },
    %{
      "plugin" => "memory",
      "name" => "Backplane Memory",
      "runtime" => "hermes",
      "target_path" => "~/.hermes/plugins/backplane-memory"
    },
    %{
      "plugin" => "memory",
      "name" => "Backplane Memory",
      "runtime" => "openclaw",
      "target_path" => "~/.openclaw/extensions/backplane-memory"
    }
  ]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      AgentManage.subscribe()
      AgentMcpServers.subscribe()
    end

    {:ok,
     assign(socket,
       current_path: "/system/host-agents",
       tabs: tabs(),
       agents: [],
       entry: nil,
       active_tab: "overview",
       agent_modal_open: false,
       create_error: nil,
       token_error: nil,
       rename_error: nil,
       delete_error: nil,
       delete_modal_open: false,
       generated_token: nil,
       revealed_token: nil,
       plugin_statuses: nil,
       plugin_result: nil,
       plugin_error: nil
     )}
  end

  defp tabs do
    [
      {"overview", dgettext("admin", "Overview")},
      {"auth", dgettext("user", "Auth")},
      {"config", dgettext("admin", "Config")},
      {"skills", dgettext("navigation", "Skills")},
      {"plugin", dgettext("admin", "Plugin")},
      {"desired", dgettext("admin", "Desired State")},
      {"sync", dgettext("admin", "Sync/MCP")},
      {"danger", dgettext("admin", "Danger")}
    ]
  end

  @impl true
  def handle_params(params, _uri, socket) do
    case socket.assigns.live_action do
      :show -> {:noreply, load_show(socket, params["id"], params["tab"])}
      _ -> {:noreply, load_index(socket)}
    end
  end

  @impl true
  def handle_info(:agents_changed, %{assigns: %{live_action: :show, entry: entry}} = socket) do
    {:noreply, load_show(socket, entry && entry.host.id, socket.assigns.active_tab)}
  end

  def handle_info(:agents_changed, socket) do
    {:noreply, load_index(socket)}
  end

  def handle_info(
        :agent_mcp_servers_changed,
        %{assigns: %{entry: %{host: host}, active_tab: "config"}} = socket
      ) do
    {:noreply, load_show(socket, host.id, "config")}
  end

  def handle_info(:agent_mcp_servers_changed, socket), do: {:noreply, socket}

  @impl true
  def handle_event(
        "save_host_mcp",
        %{"mcp" => params},
        %{assigns: %{entry: %{host: host}}} = socket
      ) do
    case AgentMcpServers.select_for_host(host, Map.get(params, "selection", [])) do
      {:ok, host} ->
        Backplane.Admin.Audit.record("host_agent.mcp.update", "host_agent", host.id)

        {:noreply,
         socket
         |> put_flash(
           :info,
           dgettext("admin", "MCP selection saved. The host will apply it on its next sync.")
         )
         |> load_show(host.id, "config")}

      {:error, _reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("errors", "Unable to save MCP selection. Review the available servers.")
         )}
    end
  end

  def handle_event("open_agent_modal", _params, socket) do
    {:noreply, assign(socket, agent_modal_open: true, create_error: nil)}
  end

  def handle_event("close_agent_modal", _params, socket) do
    {:noreply, assign(socket, agent_modal_open: false, create_error: nil)}
  end

  def handle_event("create_agent", %{"agent" => params}, socket) do
    case Hosts.create_agent_with_token(normalize_agent_params(params)) do
      {:ok, host, auth_token, token} ->
        Backplane.Admin.Audit.record("host_agent.create", "host_agent", host.id)
        generated_token = %{agent_name: host.name, token_name: auth_token.name, value: token}

        {:noreply,
         socket
         |> assign(
           agent_modal_open: false,
           create_error: nil,
           generated_token: generated_token
         )
         |> load_index()}

      {:error, changeset} ->
        {:noreply,
         assign(socket,
           create_error: changeset_summary(changeset),
           agent_modal_open: true
         )}
    end
  end

  def handle_event("refresh_plugins", _params, %{assigns: %{entry: entry}} = socket) do
    case AgentPlugins.list(entry) do
      {:ok, statuses} ->
        {:noreply,
         assign(socket,
           plugin_statuses: statuses,
           plugin_result: dgettext("admin", "Plugin status refreshed"),
           plugin_error: nil
         )}

      {:error, reason} ->
        {:noreply, assign(socket, plugin_result: nil, plugin_error: plugin_error(reason))}
    end
  end

  def handle_event("install_plugin", %{"plugin" => params}, %{assigns: %{entry: entry}} = socket) do
    case AgentPlugins.install(entry, params) do
      {:ok, status} ->
        Backplane.Admin.Audit.record("host_agent.install_plugin", "host_agent", entry.host.id)

        {:noreply,
         assign(socket,
           plugin_statuses: merge_plugin_status(socket.assigns.plugin_statuses, status),
           plugin_result: plugin_action_message(status, "installed"),
           plugin_error: nil
         )}

      {:error, reason} ->
        {:noreply, assign(socket, plugin_result: nil, plugin_error: plugin_error(reason))}
    end
  end

  def handle_event("remove_plugin", %{"plugin" => params}, %{assigns: %{entry: entry}} = socket) do
    case AgentPlugins.remove(entry, params) do
      {:ok, status} ->
        Backplane.Admin.Audit.record("host_agent.remove_plugin", "host_agent", entry.host.id)

        {:noreply,
         assign(socket,
           plugin_statuses: merge_plugin_status(socket.assigns.plugin_statuses, status),
           plugin_result: plugin_action_message(status, "removed"),
           plugin_error: nil
         )}

      {:error, reason} ->
        {:noreply, assign(socket, plugin_result: nil, plugin_error: plugin_error(reason))}
    end
  end

  def handle_event("rename_agent", %{"agent" => params}, %{assigns: %{entry: entry}} = socket) do
    case Hosts.update_agent(entry.host, normalize_agent_params(params)) do
      {:ok, host} ->
        Backplane.Admin.Audit.record("host_agent.update", "host_agent", host.id)

        {:noreply,
         socket
         |> assign(rename_error: nil)
         |> load_show(host.id, socket.assigns.active_tab)}

      {:error, changeset} ->
        {:noreply, assign(socket, rename_error: changeset_summary(changeset))}
    end
  end

  def handle_event("create_token", %{"token" => params}, %{assigns: %{entry: entry}} = socket) do
    params =
      params
      |> normalize_token_params()
      |> Map.update("name", default_token_name(entry.host), fn
        "" -> default_token_name(entry.host)
        name -> name
      end)

    case Hosts.create_auth_token_for_agent(entry.host, params) do
      {:ok, auth_token, token} ->
        Backplane.Admin.Audit.record("host_agent_token.create", "host_agent_token", auth_token.id)

        {:noreply,
         socket
         |> assign(token_error: nil, revealed_token: %{token_id: auth_token.id, value: token})
         |> load_show(entry.host.id, socket.assigns.active_tab)}

      {:error, changeset} ->
        {:noreply, assign(socket, token_error: changeset_summary(changeset))}
    end
  end

  def handle_event("reveal_token", %{"id" => id}, socket) do
    case Hosts.reveal_auth_token(id) do
      {:ok, token} ->
        {:noreply,
         assign(socket, revealed_token: %{token_id: id, value: token}, token_error: nil)}

      {:error, _reason} ->
        {:noreply, assign(socket, token_error: dgettext("errors", "Unable to reveal token"))}
    end
  end

  def handle_event("revoke_token", %{"id" => id}, %{assigns: %{entry: entry}} = socket) do
    case Hosts.revoke_auth_token_for_agent(entry.host, id) do
      {:ok, _auth_token} ->
        Backplane.Admin.Audit.record("host_agent_token.revoke", "host_agent_token", id)

        {:noreply,
         socket
         |> assign(token_error: nil, revealed_token: nil)
         |> load_show(entry.host.id, socket.assigns.active_tab)}

      {:error, _reason} ->
        {:noreply, assign(socket, token_error: dgettext("errors", "Unable to revoke token"))}
    end
  end

  def handle_event("open_delete_modal", _params, socket) do
    {:noreply, assign(socket, delete_modal_open: true, delete_error: nil)}
  end

  def handle_event("close_delete_modal", _params, socket) do
    {:noreply, assign(socket, delete_modal_open: false, delete_error: nil)}
  end

  def handle_event("delete_agent", %{"delete" => %{"confirmation" => confirmation}}, socket) do
    entry = socket.assigns.entry

    if String.trim(confirmation || "") == entry.host.name do
      case Hosts.delete_agent(entry.host) do
        {:ok, _host} ->
          Backplane.Admin.Audit.record("host_agent.delete", "host_agent", entry.host.id)
          {:noreply, push_navigate(socket, to: ~p"/system/host-agents")}

        {:error, _changeset} ->
          {:noreply,
           assign(socket,
             delete_modal_open: true,
             delete_error: dgettext("errors", "Failed to delete agent")
           )}
      end
    else
      {:noreply,
       assign(socket,
         delete_modal_open: true,
         delete_error: dgettext("errors", "Type the agent name to confirm")
       )}
    end
  end

  @impl true
  def render(%{live_action: :show} = assigns) do
    ~H"""
    <div>
      <div class="mb-6">
        <.link navigate={~p"/system/host-agents"} class="text-sm text-primary underline">
          {dgettext("navigation", "Host Agents")}
        </.link>
        <div class="mt-2 flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div>
            <h1 class="text-2xl font-bold">{@entry.host.name}</h1>
            <p class="mt-1 font-mono text-xs text-on-surface-variant">{@entry.host.id}</p>
          </div>
          <.dm_badge variant={status_variant(@entry.status)} size="sm">
            {status_label(@entry.status)}
          </.dm_badge>
        </div>
      </div>

      <.link id="host-api-services-link" navigate={~p"/system/host-agents/#{@entry.host.id}/services"} class="mb-4 inline-block text-sm text-primary">
        {dgettext("admin", "Configure API Services")}
      </.link>

      <div class="mb-6 flex flex-wrap gap-2 border-b border-outline-variant pb-2">
        <.link
          :for={{tab, label} <- @tabs}
          id={"agent-tab-#{tab}"}
          patch={~p"/system/host-agents/#{@entry.host.id}/#{tab}"}
          class={[
            "rounded px-3 py-2 text-sm font-medium",
            tab == @active_tab && "bg-primary text-on-primary",
            tab != @active_tab && "text-on-surface-variant hover:bg-surface-container-high"
          ]}
        >
          {label}
        </.link>
      </div>

      <.overview_tab :if={@active_tab == "overview"} entry={@entry} error={@rename_error} />
      <.auth_tab
        :if={@active_tab == "auth"}
        entry={@entry}
        error={@token_error}
        revealed_token={@revealed_token}
      />
      <.config_tab :if={@active_tab == "config"} entry={@entry} mcp_choices={@mcp_choices} />
      <.live_component
        :if={@active_tab == "skills"}
        module={Backplane.Admin.HostSkillSelectionComponent}
        id={"host-skills-#{@entry.host.id}"}
        host={@entry.host}
        targets={get_in(@entry.config, ["targets"])}
        inventory={@entry.skill_inventory}
        online={@entry.status == :online}
        actions_supported={Map.get(@entry, :skill_actions_supported, false)}
        controls_supported={Map.get(@entry, :skill_controls_supported, false)}
        inventory_stale={@entry.status != :online or !Map.get(@entry, :skill_inventory_current)}
      />
      <.plugin_tab
        :if={@active_tab == "plugin"}
        entry={@entry}
        statuses={@plugin_statuses}
        result={@plugin_result}
        error={@plugin_error}
      />
      <.desired_tab :if={@active_tab == "desired"} entry={@entry} />
      <.sync_tab :if={@active_tab == "sync"} entry={@entry} />
      <.danger_tab :if={@active_tab == "danger"} entry={@entry} />
      <.delete_agent_modal
        :if={@delete_modal_open}
        entry={@entry}
        error={@delete_error}
      />
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div>
      <div class="mb-6 flex flex-col gap-4 sm:flex-row sm:items-start sm:justify-between">
        <div>
          <h1 class="text-2xl font-bold">{dgettext("navigation", "Host Agent Management")}</h1>
          <p class="mt-1 text-sm text-on-surface-variant">
            {dgettext("admin", "Durable host agents, their cached manager state, and the latest live connection metadata.")}
          </p>
        </div>

        <.dm_btn
          id="open-agent-modal"
          type="button"
          variant="primary"
          size="sm"
          phx-click="open_agent_modal"
        >
          {dgettext("admin", "Add Agent")}
        </.dm_btn>
      </div>

      <.token_notice :if={@generated_token} generated_token={@generated_token} />

      <div class="overflow-x-auto rounded-md border border-outline-variant bg-surface-container">
        <table id="host-agents-table" class="min-w-full text-sm">
          <thead class="bg-surface-container-high text-on-surface">
            <tr>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Name")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Status")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Connect IP")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Agent Version")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Targets")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Last Connected")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Last Sync")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Actions")}</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-outline-variant">
            <tr :if={@agents == []}>
              <td colspan="8" class="px-3 py-6 text-center text-on-surface-variant">
                {dgettext("admin", "No host agents registered.")}
              </td>
            </tr>
            <tr :for={entry <- @agents} class="hover:bg-surface-container-high">
              <td class="px-3 py-2 align-top">
                <span class="font-medium">{entry.host.name}</span>
              </td>
              <td class="px-3 py-2 align-top">
                <.dm_badge variant={status_variant(entry.status)} size="sm">
                  {status_label(entry.status)}
                </.dm_badge>
              </td>
              <td class="px-3 py-2 align-top">{entry.connect_ip || "-"}</td>
              <td class="px-3 py-2 align-top">{agent_version(entry)}</td>
              <td class="px-3 py-2 align-top">{targets_summary(entry)}</td>
              <td class="px-3 py-2 align-top">{relative_time(entry.connected_at)}</td>
              <td class="px-3 py-2 align-top">{relative_time(entry.last_sync)}</td>
              <td class="px-3 py-2 align-top">
                <.dm_tooltip :let={tooltip_attrs} content={dgettext("common", "View")} position="bottom">
                  <.dm_btn
                    {tooltip_attrs}
                    navigate={~p"/system/host-agents/#{entry.host.id}/overview"}
                    size="xs"
                    shape="circle"
                    variant="outline"
                    aria-label={dgettext("admin", "View %{name} host agent", name: entry.host.name)}
                  >
                    <.dm_mdi name="eye" class="w-4 h-4" />
                  </.dm_btn>
                </.dm_tooltip>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <.agent_modal :if={@agent_modal_open} error={@create_error} />
    </div>
    """
  end

  defp load_index(socket) do
    assign(socket,
      current_path: "/system/host-agents",
      agents: AgentManage.list_agents(),
      entry: nil,
      active_tab: "overview",
      agent_modal_open: false,
      create_error: nil,
      token_error: nil,
      rename_error: nil,
      delete_error: nil,
      delete_modal_open: false,
      generated_token: socket.assigns.generated_token,
      revealed_token: nil,
      plugin_statuses: nil,
      plugin_result: nil,
      plugin_error: nil
    )
  end

  defp load_show(socket, nil, _tab) do
    socket
    |> put_flash(:error, dgettext("errors", "Host agent not found"))
    |> push_navigate(to: ~p"/system/host-agents")
  end

  defp load_show(socket, id, tab) do
    {active_tab, redirect?} = normalize_tab(tab)

    with {:error, :not_found} <- AgentManage.get_agent(id),
         %Host{} = host <- Hosts.get_host(id),
         {:ok, _pid} <- AgentManage.ensure_agent(host) do
      AgentManage.get_agent(id)
    end
    |> case do
      {:ok, entry} ->
        socket =
          assign(socket,
            current_path: "/system/host-agents/#{entry.host.id}/#{active_tab}",
            agents: [],
            entry: entry,
            active_tab: active_tab,
            mcp_choices:
              if(active_tab == "config", do: AgentMcpServers.choices(entry.host), else: []),
            agent_modal_open: false,
            create_error: nil,
            delete_modal_open: socket.assigns.delete_modal_open
          )

        if redirect? do
          push_patch(socket, to: ~p"/system/host-agents/#{entry.host.id}/#{active_tab}")
        else
          socket
        end

      _ ->
        load_show(socket, nil, tab)
    end
  end

  defp normalize_tab(tab) when tab in @tab_ids, do: {tab, false}
  defp normalize_tab(_tab), do: {@default_tab, true}

  defp normalize_agent_params(params) do
    params
    |> Map.update("name", "", &String.trim/1)
  end

  defp normalize_token_params(params) do
    Map.update(params, "name", "", &String.trim/1)
  end

  defp overview_tab(assigns) do
    ~H"""
    <div class="grid grid-cols-1 gap-6 xl:grid-cols-[minmax(0,1fr)_24rem]">
      <.dm_card variant="bordered">
        <:title>{dgettext("admin", "Overview")}</:title>
        <dl class="grid grid-cols-1 gap-4 text-sm sm:grid-cols-2">
          <div>
            <dt class="font-medium">{dgettext("common", "Status")}</dt>
            <dd class="text-on-surface-variant">{status_label(@entry.status)}</dd>
          </div>
          <div>
            <dt class="font-medium">{dgettext("admin", "Connect IP")}</dt>
            <dd class="text-on-surface-variant">{connect_ip(@entry)}</dd>
          </div>
          <div>
            <dt class="font-medium">{dgettext("admin", "IP Source")}</dt>
            <dd class="text-on-surface-variant">{@entry.connect_ip_source || "-"}</dd>
          </div>
          <div>
            <dt class="font-medium">{dgettext("admin", "Agent Version")}</dt>
            <dd class="text-on-surface-variant">{agent_version(@entry)}</dd>
          </div>
          <div>
            <dt class="font-medium">{dgettext("admin", "Targets")}</dt>
            <dd class="text-on-surface-variant">{targets_summary(@entry)}</dd>
          </div>
          <div>
            <dt class="font-medium">{dgettext("admin", "Connected")}</dt>
            <dd class="text-on-surface-variant">{relative_time(@entry.connected_at)}</dd>
          </div>
        </dl>
      </.dm_card>

      <.dm_card variant="bordered">
        <:title>{dgettext("common", "Name")}</:title>
        <form id="agent-name-form" phx-submit="rename_agent" class="space-y-4">
          <.dm_input
            id="agent-name"
            name="agent[name]"
            label={dgettext("common", "Name")}
            value={@entry.host.name}
          />
          <p :if={@error} class="text-sm text-error">{@error}</p>
          <.dm_btn type="submit" variant="primary" size="sm">{dgettext("common", "Save")}</.dm_btn>
        </form>
      </.dm_card>
    </div>
    """
  end

  defp auth_tab(assigns) do
    ~H"""
    <div class="space-y-6">
      <.token_notice :if={@revealed_token} generated_token={%{value: @revealed_token.value}} />

      <.dm_card variant="bordered">
        <:title>{dgettext("user", "Auth Tokens")}</:title>
        <p :if={@error} class="mb-3 text-sm text-error">{@error}</p>

        <div :if={@entry.tokens == []} class="text-sm text-on-surface-variant">
          {dgettext("user", "No tokens assigned.")}
        </div>

        <div :if={@entry.tokens != []} class="overflow-x-auto">
          <table id="agent-auth-table" class="min-w-full text-sm">
            <thead class="bg-surface-container-high text-on-surface">
              <tr>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Name")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Actions")}</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-outline-variant">
              <tr :for={token <- @entry.tokens}>
                <td class="px-3 py-2 align-top">{token.name}</td>
                <td class="px-3 py-2 align-top">
                  <div class="flex flex-wrap gap-1">
                    <.dm_tooltip :let={tooltip_attrs} content={dgettext("admin", "Reveal")} position="bottom">
                      <.dm_btn {tooltip_attrs}
                        id={"reveal-token-#{token.id}"}
                        type="button"
                        variant="outline"
                        size="xs"
                        shape="circle"
                        aria-label={dgettext("admin", "Reveal %{name} token", name: token.name)}
                        phx-click="reveal_token"
                        phx-value-id={token.id}
                      >
                        <.dm_mdi name="eye" class="w-4 h-4" />
                      </.dm_btn>
                    </.dm_tooltip>
                    <.dm_tooltip :let={tooltip_attrs} content={dgettext("admin", "Revoke")} position="bottom">
                      <.dm_btn {tooltip_attrs}
                        id={"revoke-token-#{token.id}"}
                        type="button"
                        variant="error"
                        size="xs"
                        shape="circle"
                        aria-label={dgettext("admin", "Revoke %{name} token", name: token.name)}
                        phx-click="revoke_token"
                        phx-value-id={token.id}
                      >
                        <.dm_mdi name="key-remove" class="w-4 h-4" />
                      </.dm_btn>
                    </.dm_tooltip>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.dm_card>

      <.dm_card variant="bordered">
        <:title>{dgettext("user", "Create Token")}</:title>
        <form id="create-agent-token-form" phx-submit="create_token" class="space-y-4">
          <.dm_input
            id="token-name"
            name="token[name]"
            label={dgettext("common", "Name")}
            value={default_token_name(@entry.host)}
          />
          <.dm_btn type="submit" variant="primary" size="sm">{dgettext("user", "Create Token")}</.dm_btn>
        </form>
      </.dm_card>
    </div>
    """
  end

  defp config_tab(assigns) do
    ~H"""
    <div class="space-y-6">
      <.dm_card variant="bordered">
        <:title>{dgettext("admin", "Host Agent MCP")}</:title>
        <p class="mb-4 text-sm text-on-surface-variant">
          {dgettext("admin", "Choose which MCP servers this host provides. Chrome DevTools also requires local CDP configuration.")}
          <.link navigate={~p"/mcp/agent"} class="text-primary underline">{dgettext("admin", "Manage hosted MCP")}</.link>
          <.link navigate={~p"/mcp/agent/proxied?#{%{host: @entry.host.id}}"} class="ms-2 text-primary underline">
            {dgettext("admin", "Configure proxied MCP")}
          </.link>
        </p>
        <.form for={%{}} as={:mcp} id="host-mcp-selection" phx-submit="save_host_mcp" class="space-y-4">
          <input type="hidden" name="mcp[present]" value="true" />
          <fieldset class="space-y-2">
            <legend class="sr-only">{dgettext("admin", "MCP servers for this host")}</legend>
            <div :for={server <- @mcp_choices} class="flex flex-wrap items-center gap-2 text-sm">
              <label class="flex items-center gap-2" for={"host-mcp-#{server.id}"}>
                <input
                  id={"host-mcp-#{server.id}"}
                  class="checkbox checkbox-sm"
                  type="checkbox"
                  name="mcp[selection][]"
                  value={server.id}
                  checked={server.selected}
                />
                {server.name}
                <span class="font-mono text-xs text-on-surface-variant">{server.prefix}::</span>
              </label>
              <.dm_badge :if={!server.enabled} variant="warning" size="sm">{dgettext("admin", "Disabled in catalog")}</.dm_badge>
            </div>
          </fieldset>
          <.dm_btn type="submit" size="sm" variant="primary" phx-disable-with={dgettext("common", "Saving...")}>
            {dgettext("admin", "Save MCP selection")}
          </.dm_btn>
        </.form>
      </.dm_card>

      <.dm_card variant="bordered">
        <:title>{dgettext("admin", "Setup Example")}</:title>
        <div class="space-y-4 text-sm">
          <p class="text-on-surface-variant">
            {dgettext("admin", "Use this host ID with an assigned token on the host agent.")}
          </p>
          <pre
            id="setup-example-yaml"
            class="overflow-x-auto rounded-md bg-surface-container-high p-4 text-xs"
          ><code class="language-yaml">{agent_yaml(@entry)}</code></pre>
        </div>
      </.dm_card>

      <.dm_card variant="bordered">
        <:title>{dgettext("admin", "Reported Config")}</:title>
        <div :if={is_nil(@entry.config)} class="text-sm text-on-surface-variant">
          {dgettext("admin", "Config not reported yet.")}
        </div>

        <div :if={@entry.config} class="space-y-4">
          <p :if={config_stale?(@entry)} id="host-report-stale" class="text-sm text-warning">{dgettext("admin", "Last-known report; stale since disconnect or reconnect.")}</p>
          <dl class="space-y-2 text-sm">
            <div id="host-local-settings-report"><dt class="font-medium">{dgettext("admin", "Local settings applied")}</dt><dd>{get_in(@entry.config, ["local_settings_applied_at"]) || dgettext("admin", "Unavailable")}</dd><dd>{dgettext("admin", "Report received: %{time}", time: report_timestamp(Map.get(@entry, :config_reported_at)))}</dd></div>
          </dl>
          <pre
            id="reported-config-yaml"
            class="overflow-x-auto rounded-md bg-surface-container-high p-4 text-xs"
          ><code class="language-yaml">{yaml(@entry.config)}</code></pre>
        </div>
      </.dm_card>
    </div>
    """
  end

  defp plugin_tab(assigns) do
    assigns =
      assigns
      |> assign(:plugin_rows, plugin_rows(assigns.statuses))
      |> assign(:plugin_endpoint, plugin_endpoint(assigns.entry))
      |> assign(:plugin_example, plugin_example(assigns.entry))

    ~H"""
    <div class="space-y-6">
      <.dm_card variant="bordered">
        <:title>{dgettext("admin", "Packaged Plugins")}</:title>
        <div class="mb-4 flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
          <div class="text-sm text-on-surface-variant">
            {dgettext("admin", "Memory is the only packaged plugin currently available; install it for any supported client.")}
          </div>
          <.dm_btn id="refresh-plugin-status" type="button" size="sm" variant="outline" phx-click="refresh_plugins">
            {dgettext("common", "Refresh")}
          </.dm_btn>
        </div>

        <p :if={@result} class="mb-3 text-sm text-success">{@result}</p>
        <p :if={@error} class="mb-3 text-sm text-error">{@error}</p>

        <div class="overflow-x-auto">
          <table id="host-agent-plugins-table" class="min-w-full text-sm">
            <thead class="bg-surface-container-high text-on-surface">
              <tr>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Plugin")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Runtime")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Status")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Target")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Actions")}</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-outline-variant">
              <tr :for={row <- @plugin_rows}>
                <td class="px-3 py-2 align-top font-medium">{row["name"]}</td>
                <td class="px-3 py-2 align-top">{runtime_label(row["runtime"])}</td>
                <td class="px-3 py-2 align-top">
                  <.dm_badge variant={plugin_status_variant(row)} size="sm">
                    {plugin_status_label(row)}
                  </.dm_badge>
                </td>
                <td class="px-3 py-2 align-top">
                  <code class="text-xs break-all">{row["target_path"]}</code>
                  <div :if={next_steps(row) != []} class="mt-2 space-y-1">
                    <div class="text-xs font-medium">{dgettext("admin", "Next steps")}</div>
                    <code :for={step <- next_steps(row)} class="block text-xs break-all">{step}</code>
                  </div>
                </td>
                <td class="px-3 py-2 align-top">
                  <div class="flex flex-wrap gap-2">
                    <form id={"install-plugin-#{row["runtime"]}"} phx-submit="install_plugin">
                      <input type="hidden" name="plugin[plugin]" value={row["plugin"]} />
                      <input type="hidden" name="plugin[runtime]" value={row["runtime"]} />
                      <input type="hidden" name="plugin[force]" value="true" />
                      <.dm_btn type="submit" size="xs" variant="primary">
                        {dgettext("admin", "Install")}
                      </.dm_btn>
                    </form>
                    <form id={"remove-plugin-#{row["runtime"]}"} phx-submit="remove_plugin">
                      <input type="hidden" name="plugin[plugin]" value={row["plugin"]} />
                      <input type="hidden" name="plugin[runtime]" value={row["runtime"]} />
                      <.dm_btn type="submit" size="xs" variant="outline">
                        {dgettext("admin", "Remove")}
                      </.dm_btn>
                    </form>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.dm_card>

      <.dm_card variant="bordered">
        <:title>{dgettext("admin", "Plugin Config")}</:title>
        <dl class="mb-4 grid grid-cols-1 gap-4 text-sm sm:grid-cols-2">
          <div>
            <dt class="font-medium">{dgettext("admin", "Local MCP Endpoint")}</dt>
            <dd class="text-on-surface-variant break-all">{@plugin_endpoint}</dd>
          </div>
          <div>
            <dt class="font-medium">{dgettext("admin", "Tool Prefix")}</dt>
            <dd class="text-on-surface-variant">host_agent</dd>
          </div>
        </dl>
        <pre class="overflow-x-auto rounded-md bg-surface-container-high p-4 text-xs"><code>{@plugin_example}</code></pre>
      </.dm_card>
    </div>
    """
  end

  defp desired_tab(assigns) do
    assigns = assign(assigns, desired: desired_state(assigns.entry))

    ~H"""
    <.dm_card variant="bordered">
      <:title>{dgettext("admin", "Desired State")}</:title>
      <pre class="overflow-x-auto rounded-md bg-surface-container-high p-4 text-xs"><code>{json(@desired)}</code></pre>
    </.dm_card>
    """
  end

  defp sync_tab(assigns) do
    assigns = assign(assigns, desired: desired_state(assigns.entry))

    ~H"""
    <div class="grid grid-cols-1 gap-6 md:grid-cols-2">
      <div id="host-memory-health"><.memory_health entry={@entry} /></div>
      <.dm_card variant="bordered">
        <:title>{dgettext("admin", "Sync")}</:title>
        <dl class="space-y-3 text-sm">
          <div>
            <dt class="font-medium">{dgettext("admin", "Last Sync")}</dt>
            <dd class="text-on-surface-variant">{relative_time(@entry.last_sync)}</dd>
          </div>
          <div>
            <dt class="font-medium">{dgettext("admin", "Last Error")}</dt>
            <dd class="text-on-surface-variant">{@entry.last_error || "-"}</dd>
          </div>
        </dl>
      </.dm_card>

      <.dm_card variant="bordered">
        <:title>{dgettext("admin", "MCP")}</:title>
        <dl class="space-y-3 text-sm">
          <div>
            <dt class="font-medium">{dgettext("admin", "Desired Servers")}</dt>
            <dd class="text-on-surface-variant">{length(@desired.native_mcp_prefixes) + length(@desired.mcp_servers)}</dd>
          </div>
          <div>
            <dt class="font-medium">{dgettext("admin", "Desired Skills")}</dt>
            <dd class="text-on-surface-variant">{length(@desired.skills)}</dd>
          </div>
        </dl>
      </.dm_card>
    </div>
    """
  end

  @doc false
  attr(:entry, :map, required: true)

  def memory_health(assigns) do
    memory = get_in(assigns.entry, [:runtime, :memory]) || %{}
    failed = memory["outbox_failed"]

    assigns =
      assigns
      |> assign(:memory, memory)
      |> assign(:memory_disabled, memory["status"] == "disabled")
      |> assign(:memory_unavailable, memory["status"] == "unavailable")
      |> assign(:failed_uploads, failed)
      |> assign(:failed_warning, is_integer(failed) and failed > 0)
      |> assign(:last_error, memory["last_error"])
      |> assign(:last_failed_error, memory["last_failed_error"])

    ~H"""
    <.dm_card variant="bordered">
      <:title>{dgettext("admin", "Memory health")}</:title>
      <p :if={is_map(get_in(@entry, [:runtime, :memory])) and report_stale?(@entry)} class="mb-3 text-sm text-warning">{dgettext("admin", "Last-known Memory report; stale since disconnect or reconnect.")}</p>
      <p :if={@memory_disabled} class="mb-3 text-sm text-on-surface-variant">{dgettext("admin", "Local memory is disabled on this host.")}</p>
      <p :if={@memory_unavailable} class="mb-3 text-sm text-on-surface-variant">{dgettext("admin", "Local memory store is not running.")}</p>
      <dl :if={not @memory_disabled and not @memory_unavailable} class="grid grid-cols-1 gap-3 text-sm sm:grid-cols-2">
        <div><dt class="font-medium">{dgettext("admin", "Pending uploads: %{count}", count: memory_value(@memory["outbox_pending"]))}</dt></div>
        <div>
          <dt class="font-medium">
            {dgettext("admin", "Failed uploads: %{count}", count: memory_value(@failed_uploads))}
            <.dm_badge :if={@failed_warning} variant="warning">{dgettext("admin", "Needs attention")}</.dm_badge>
          </dt>
          <dd :if={@failed_warning and is_binary(@last_failed_error) and @last_failed_error != ""} id="host-memory-failed-error" class="break-all text-warning">{@last_failed_error}</dd>
        </div>
        <div><dt class="font-medium">{dgettext("admin", "Local records: %{count}", count: memory_value(@memory["local_records"]))}</dt></div>
        <div><dt class="font-medium">{dgettext("admin", "Last sync: %{time}", time: memory_value(@memory["last_sync_at"]))}</dt></div>
        <div :if={is_binary(@last_error) and @last_error != ""}><dt class="font-medium">{dgettext("admin", "Last error")}</dt><dd class="break-all text-on-surface-variant">{@last_error}</dd></div>
      </dl>
      <dl class="mt-3 text-sm">
        <div><dt class="font-medium">{dgettext("admin", "Last heartbeat: %{time}", time: report_timestamp(@entry.last_heartbeat_at))}</dt></div>
      </dl>
      <dl :if={@entry.config} class="mt-3 space-y-2 text-sm">
        <div :if={config_stale?(@entry)} class="text-warning">{dgettext("admin", "Last-known local settings; stale.")}</div>
        <div><dt class="font-medium">{dgettext("admin", "Local settings applied")}</dt><dd>{get_in(@entry.config, ["local_settings_applied_at"]) || dgettext("admin", "Unavailable")}</dd></div>
      </dl>
    </.dm_card>
    """
  end

  defp memory_value(nil), do: dgettext("admin", "Unavailable")
  defp memory_value(value), do: value

  defp report_timestamp(%DateTime{} = time), do: DateTime.to_iso8601(time)
  defp report_timestamp(_), do: dgettext("admin", "Unavailable")

  defp config_stale?(entry) do
    entry.status != :online or
      (match?(%DateTime{}, entry.connected_at) and
         (is_nil(Map.get(entry, :config_reported_at)) or
            DateTime.compare(entry.config_reported_at, entry.connected_at) == :lt))
  end

  defp report_stale?(entry) do
    entry.status != :online or
      (match?(%DateTime{}, entry.connected_at) and
         (is_nil(entry.last_heartbeat_at) or
            DateTime.compare(entry.last_heartbeat_at, entry.connected_at) == :lt))
  end

  defp danger_tab(assigns) do
    ~H"""
    <.dm_card variant="bordered">
      <:title>{dgettext("admin", "Delete Agent")}</:title>
      <div class="space-y-4">
        <p class="text-sm text-on-surface-variant">
          {dgettext("admin", "Delete this agent and revoke its assigned tokens.")}
        </p>
        <.dm_btn
          id="open-delete-agent-modal"
          type="button"
          variant="error"
          size="sm"
          phx-click="open_delete_modal"
        >
          {dgettext("admin", "Delete Agent")}
        </.dm_btn>
      </div>
    </.dm_card>
    """
  end

  defp delete_agent_modal(assigns) do
    ~H"""
    <div
      id="delete-agent-modal"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/40 px-4 py-6"
      role="dialog"
      aria-modal="true"
      aria-labelledby="delete-agent-modal-title"
    >
      <div class="w-full max-w-lg rounded-lg border border-outline-variant bg-surface shadow-xl">
        <div class="flex items-center justify-between border-b border-outline-variant px-5 py-4">
          <h2 id="delete-agent-modal-title" class="text-lg font-semibold text-on-surface">
            {dgettext("admin", "Delete Agent")}
          </h2>
          <button
            type="button"
            class="rounded px-2 py-1 text-sm text-on-surface-variant hover:bg-surface-container-high hover:text-on-surface"
            phx-click="close_delete_modal"
            aria-label={dgettext("common", "Close")}
          >
            x
          </button>
        </div>
        <div class="px-5 py-5">
          <form id="delete-agent-form" phx-submit="delete_agent" class="space-y-4">
            <p class="text-sm text-on-surface-variant">
              {dgettext("admin", "Type")} <strong>{@entry.host.name}</strong> {dgettext("admin", "to delete this agent and revoke its assigned tokens.")}
            </p>
            <.dm_input
              id="delete-confirmation"
              name="delete[confirmation]"
              label={dgettext("admin", "Agent name")}
              value=""
            />
            <p :if={@error} class="text-sm text-error">{@error}</p>
            <div class="flex flex-wrap justify-end gap-2">
              <.dm_btn type="button" variant="outline" size="sm" phx-click="close_delete_modal">
                {dgettext("common", "Cancel")}
              </.dm_btn>
              <.dm_btn type="submit" variant="error" size="sm">{dgettext("admin", "Delete Agent")}</.dm_btn>
            </div>
          </form>
        </div>
      </div>
    </div>
    """
  end

  defp agent_modal(assigns) do
    ~H"""
    <div
      id="host-agent-modal"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/40 px-4 py-6"
      role="dialog"
      aria-modal="true"
      aria-labelledby="host-agent-modal-title"
    >
      <div class="w-full max-w-lg rounded-lg border border-outline-variant bg-surface shadow-xl">
        <div class="flex items-center justify-between border-b border-outline-variant px-5 py-4">
          <h2 id="host-agent-modal-title" class="text-lg font-semibold text-on-surface">
            {dgettext("admin", "Add Agent")}
          </h2>
          <button
            type="button"
            class="rounded px-2 py-1 text-sm text-on-surface-variant hover:bg-surface-container-high hover:text-on-surface"
            phx-click="close_agent_modal"
            aria-label={dgettext("common", "Close")}
          >
            x
          </button>
        </div>
        <div class="px-5 py-5">
          <form id="host-agent-form" phx-submit="create_agent" class="space-y-4">
            <.dm_input
              id="agent-name"
              name="agent[name]"
              label={dgettext("common", "Name")}
              value=""
              placeholder={dgettext("admin", "workstation")}
            />
            <p :if={@error} class="text-sm text-error">{@error}</p>
            <div class="flex flex-wrap justify-end gap-2">
              <.dm_btn type="button" variant="outline" size="sm" phx-click="close_agent_modal">
                {dgettext("common", "Cancel")}
              </.dm_btn>
              <.dm_btn type="submit" variant="primary" size="sm">{dgettext("admin", "Add Agent")}</.dm_btn>
            </div>
          </form>
        </div>
      </div>
    </div>
    """
  end

  defp token_notice(assigns) do
    ~H"""
    <div class="mb-6 rounded-md border border-warning bg-surface-container px-4 py-3">
      <div class="text-sm font-medium text-warning">{dgettext("admin", "Host agent token")}</div>
      <p class="mt-1 text-xs text-on-surface-variant">{dgettext("admin", "Copy this value for the host agent config.")}</p>
      <code class="mt-3 block rounded bg-surface-container-high px-3 py-2 font-mono text-xs break-all text-warning">
        {@generated_token.value}
      </code>
    </div>
    """
  end

  defp agent_yaml(entry) do
    """
    # Backplane host agent configuration
    agent:
      host_id: #{entry.host.id}
      machine_name: #{entry.host.name}
      hub_url: #{hub_url_hint()}
      token: REPLACE_WITH_AUTH_TOKEN
      interval_ms: 60000
      manifest_path: ~/.local/share/backplane/host_agent/manifest.json
      work_dir: ~/.local/share/backplane/host_agent

      # Local Memory HTTP API. Bind 127.0.0.1 and set http_port to expose
      # /memory/:agent_id/mcp and /memory/:agent_id/call/:method to processes
      # on this host. Set http_port to 0 to disable.
      http_bind: 127.0.0.1
      http_port: 4222

    memory:
      enabled: true
      db_path: ~/.local/share/backplane/host_agent/memory/host_agent_memory.db
      sync_interval_ms: 5000
      sync_batch_size: 50

    telemetry:
      enabled: true
      dir: ~/.local/share/backplane/host_agent/telemetry
      sync_interval_ms: 10000
      sync_batch_size: 100
      retention_days: 14

    targets:
      - name: agents
        runtime: agent-skills
        path: ~/.agents/skills
        enabled: true
    """
  end

  defp default_token_name(host), do: dgettext("admin", "%{name} token", name: host.name)

  defp connect_ip(%{connect_ip: nil}), do: "-"
  defp connect_ip(%{connect_ip: ip, connect_ip_source: nil}), do: ip
  defp connect_ip(%{connect_ip: ip, connect_ip_source: source}), do: "#{ip} (#{source})"

  defp agent_version(%{runtime: %{agent_version: version}}) when is_binary(version), do: version
  defp agent_version(_entry), do: "-"

  defp targets_summary(%{runtime: %{targets: targets}}) when is_list(targets) do
    targets
    |> Enum.map(fn
      %{"name" => name} -> name
      %{name: name} -> name
      name when is_binary(name) -> name
      _target -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> to_string(length(targets))
      names -> Enum.join(names, ", ")
    end
  end

  defp targets_summary(_entry), do: "0"

  defp plugin_rows(statuses) when is_list(statuses) do
    status_by_key =
      Map.new(statuses, fn status ->
        {{status["plugin"], status["runtime"]}, status}
      end)

    Enum.map(@memory_plugin_rows, fn row ->
      Map.merge(row, Map.get(status_by_key, {row["plugin"], row["runtime"]}, %{}))
    end)
  end

  defp plugin_rows(_statuses), do: @memory_plugin_rows

  defp merge_plugin_status(statuses, status) when is_map(status) do
    statuses
    |> List.wrap()
    |> Enum.reject(&(&1["plugin"] == status["plugin"] and &1["runtime"] == status["runtime"]))
    |> Kernel.++([status])
  end

  defp plugin_status_label(%{"valid" => true}), do: dgettext("admin", "Installed")
  defp plugin_status_label(%{"installed" => true}), do: dgettext("admin", "Invalid")
  defp plugin_status_label(%{"installed" => false}), do: dgettext("admin", "Not installed")
  defp plugin_status_label(_row), do: dgettext("admin", "Unknown")

  defp plugin_status_variant(%{"valid" => true}), do: "success"
  defp plugin_status_variant(%{"installed" => true}), do: "warning"
  defp plugin_status_variant(%{"installed" => false}), do: "neutral"
  defp plugin_status_variant(_row), do: "info"

  defp plugin_endpoint(entry) do
    case AgentPlugins.endpoint(entry) do
      {:ok, url} ->
        url

      {:error, reason} ->
        dgettext("errors", "Unavailable: %{reason}", reason: plugin_error(reason))
    end
  end

  defp plugin_example(entry) do
    url =
      case AgentPlugins.endpoint(entry) do
        {:ok, endpoint} -> endpoint
        {:error, _reason} -> "http://127.0.0.1:4222/memory/backplane-admin/mcp"
      end

    body = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{
        "name" => "host_agent::install_plugin",
        "arguments" => %{"plugin" => "memory", "runtime" => "hermes"}
      }
    }

    """
    curl -s -X POST #{url} \\
      -H 'content-type: application/json' \\
      -d '#{Formata.JSON.encode!(body)}'
    """
  end

  defp plugin_action_message(status, action) do
    name = status["name"] || status["plugin"]
    runtime = runtime_label(status["runtime"])

    base =
      case action do
        "installed" ->
          dgettext("admin", "%{name} %{runtime} installed", name: name, runtime: runtime)

        "removed" ->
          dgettext("admin", "%{name} %{runtime} removed", name: name, runtime: runtime)
      end

    case next_steps(status) do
      [] ->
        base

      steps ->
        dgettext("admin", "%{message}. Next steps: %{steps}",
          message: base,
          steps: Enum.join(steps, " ; ")
        )
    end
  end

  defp next_steps(%{"next_steps" => steps}) when is_list(steps),
    do: Enum.filter(steps, &is_binary/1)

  defp next_steps(_status), do: []

  defp plugin_error(:http_disabled),
    do: dgettext("errors", "host-agent HTTP endpoint is disabled")

  defp plugin_error(:http_unavailable),
    do: dgettext("errors", "host-agent HTTP endpoint is unavailable")

  defp plugin_error(:connect_ip_unavailable),
    do: dgettext("errors", "host-agent connect IP is unavailable")

  defp plugin_error(%{__struct__: struct, reason: reason}) when is_atom(struct),
    do: "#{inspect(struct)}: #{inspect(reason)}"

  defp plugin_error({:http_error, status, _body}),
    do: dgettext("errors", "HTTP %{status}", status: status)

  defp plugin_error({:unexpected_result, result}),
    do: dgettext("errors", "unexpected result: %{result}", result: inspect(result))

  defp plugin_error({:unexpected_response, response}),
    do: dgettext("errors", "unexpected response: %{response}", response: inspect(response))

  defp plugin_error(reason) when is_binary(reason), do: reason
  defp plugin_error(reason), do: inspect(reason)

  defp runtime_label("claude_code"), do: "Claude Code"
  defp runtime_label("codex"), do: "Codex"
  defp runtime_label("cursor"), do: "Cursor"
  defp runtime_label("hermes"), do: "Hermes"
  defp runtime_label("openclaw"), do: "OpenClaw"
  defp runtime_label(runtime) when is_binary(runtime), do: String.capitalize(runtime)
  defp runtime_label(_runtime), do: dgettext("admin", "Unknown")

  defp status_label(:online), do: dgettext("admin", "Online")
  defp status_label(:offline), do: dgettext("admin", "Offline")
  defp status_label("online"), do: dgettext("admin", "Online")
  defp status_label("offline"), do: dgettext("admin", "Offline")

  defp status_label(status) when is_atom(status),
    do: status |> Atom.to_string() |> String.capitalize()

  defp status_label(status) when is_binary(status), do: String.capitalize(status)
  defp status_label(_status), do: dgettext("admin", "Unknown")

  defp status_variant(:online), do: "success"
  defp status_variant(:offline), do: "neutral"
  defp status_variant("online"), do: "success"
  defp status_variant("connected"), do: "success"
  defp status_variant("installed"), do: "success"
  defp status_variant("failed"), do: "error"
  defp status_variant("error"), do: "error"
  defp status_variant(_status), do: "info"

  defp relative_time(nil), do: dgettext("admin", "Never")

  defp relative_time(datetime) do
    diff = DateTime.diff(DateTime.utc_now(), datetime, :second)

    cond do
      diff < 60 -> dgettext("admin", "%{count}s ago", count: diff)
      diff < 3600 -> dgettext("admin", "%{count}m ago", count: div(diff, 60))
      diff < 86_400 -> dgettext("admin", "%{count}h ago", count: div(diff, 3600))
      true -> dgettext("admin", "%{count}d ago", count: div(diff, 86_400))
    end
  end

  defp json(value), do: Formata.JSON.encode!(value, pretty: true)

  defp yaml(value) do
    value
    |> yaml_lines(0)
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  defp yaml_lines(map, indent) when is_map(map) do
    map
    |> ordered_yaml_entries()
    |> Enum.flat_map(fn {key, value} ->
      yaml_entry_lines(to_string(key), value, indent)
    end)
  end

  defp yaml_lines(list, indent) when is_list(list) do
    Enum.flat_map(list, fn
      value when is_map(value) or is_list(value) ->
        [yaml_indent(indent) <> "-"] ++ yaml_lines(value, indent + 2)

      value ->
        [yaml_indent(indent) <> "- " <> yaml_scalar(value)]
    end)
  end

  defp yaml_lines(value, indent), do: [yaml_indent(indent) <> yaml_scalar(value)]

  defp yaml_entry_lines(key, value, indent) when is_map(value) or is_list(value) do
    [yaml_indent(indent) <> key <> ":"] ++ yaml_lines(value, indent + 2)
  end

  defp yaml_entry_lines(key, value, indent) do
    [yaml_indent(indent) <> key <> ": " <> yaml_scalar(value)]
  end

  defp ordered_yaml_entries(map) do
    Enum.sort_by(map, fn {key, _value} ->
      key = to_string(key)
      {yaml_key_rank(key), key}
    end)
  end

  defp yaml_key_rank(key) do
    [
      "agent",
      "host_id",
      "machine_name",
      "hub_url",
      "token",
      "interval_ms",
      "manifest_path",
      "work_dir",
      "http_bind",
      "http_port",
      "memory",
      "enabled",
      "db_path",
      "sync_interval_ms",
      "sync_batch_size",
      "telemetry",
      "dir",
      "retention_days",
      "targets",
      "name",
      "runtime",
      "path"
    ]
    |> Enum.find_index(&(&1 == key))
    |> case do
      nil -> 10_000
      rank -> rank
    end
  end

  defp yaml_scalar(nil), do: "null"
  defp yaml_scalar(value) when is_binary(value), do: value
  defp yaml_scalar(value) when is_boolean(value), do: to_string(value)
  defp yaml_scalar(value) when is_number(value), do: to_string(value)
  defp yaml_scalar(value), do: inspect(value)

  defp yaml_indent(indent), do: String.duplicate(" ", indent)

  defp desired_state(%{host: %Host{} = host}) do
    {:ok, desired} = DesiredState.for_host(host)
    desired
  end

  defp hub_url_hint do
    Backplane.WebOrigins.api_base_url()
  end

  defp changeset_summary(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, opts} ->
      Enum.reduce(opts, message, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
    |> Enum.flat_map(fn {field, messages} ->
      Enum.map(messages, &dgettext("errors", "%{field} %{message}", field: field, message: &1))
    end)
    |> Enum.join(", ")
  end
end
