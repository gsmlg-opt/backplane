defmodule Backplane.Admin.HostAgentsLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.HostAgentDetails

  alias Backplane.MCP.HostAgentProxy
  alias Backplane.Settings
  alias Backplane.Skills.{AgentManage, AgentMcpServers, AgentPlugins, DesiredState, Host, Hosts}

  @proxy_setting HostAgentProxy.setting_key()

  @tab_ids ~w(overview auth config mcp skills plugin status danger)
  @config_sections ~w(file setup reported desired)
  @default_tab "overview"

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      AgentManage.subscribe()
      AgentMcpServers.subscribe()
      Settings.subscribe()
    end

    {:ok,
     assign(socket,
       current_path: "/system/host-agents",
       agents: [],
       selected_agents: MapSet.new(),
       agent_syncs: %{},
       confirm_sync: false,
       entry: nil,
       active_tab: "overview",
       config_section: "file",
       status_timer: nil,
       status_now: DateTime.utc_now(),
       agent_modal_open: false,
       create_error: nil,
       token_name: nil,
       token_error: nil,
       rename_name: nil,
       rename_error: nil,
       delete_error: nil,
       delete_modal_open: false,
       generated_token: nil,
       revealed_token: nil,
       plugin_modal: nil,
       plugin_statuses: [],
       plugin_result: nil,
       plugin_error: nil,
       plugin_repairing: nil
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = status_clock(socket, params["tab"] in ["status", "sync"])
    socket = assign(socket, token_name: nil, token_error: nil)

    case socket.assigns.live_action do
      :show ->
        socket = if params["tab"] == "overview", do: socket, else: close_rename(socket)

        socket =
          cond do
            params["id"] != get_in(socket.assigns, [:entry, :host, Access.key(:id)]) ->
              assign(socket,
                plugin_modal: nil,
                plugin_statuses: [],
                plugin_result: nil,
                plugin_error: nil
              )

            params["tab"] != "plugin" ->
              assign(socket, :plugin_modal, nil)

            true ->
              socket
          end

        {:noreply,
         socket
         |> assign(:config_section, config_section(params))
         |> load_show(params["id"], params["tab"])}

      _ ->
        {:noreply, load_index(socket)}
    end
  end

  @impl true
  def handle_info(:status_tick, socket) do
    {:noreply, assign(socket, :status_now, DateTime.utc_now())}
  end

  def handle_info(:close_host_plugin_install, socket) do
    {:noreply, assign(socket, :plugin_modal, nil)}
  end

  def handle_info({:host_plugin_installed, host_id, status}, %{assigns: %{entry: entry}} = socket) do
    Backplane.Admin.Audit.record("host_agent.install_plugin", "host_agent", host_id)

    if entry && entry.host.id == host_id do
      {:noreply,
       assign(socket,
         plugin_modal: nil,
         plugin_statuses: merge_plugin_status(socket.assigns.plugin_statuses, status),
         plugin_result: plugin_action_message(status, "installed"),
         plugin_error: nil
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:agents_changed, %{assigns: %{live_action: :show, entry: entry}} = socket) do
    {:noreply, load_show(socket, entry && entry.host.id, socket.assigns.active_tab)}
  end

  def handle_info(:agents_changed, socket) do
    {:noreply, load_index(socket)}
  end

  def handle_info(
        :agent_mcp_servers_changed,
        %{assigns: %{entry: %{host: host}, active_tab: "mcp"}} = socket
      ) do
    {:noreply, load_show(socket, host.id, "mcp")}
  end

  def handle_info(:agent_mcp_servers_changed, socket), do: {:noreply, socket}

  def handle_info(
        {:setting_changed, @proxy_setting, _},
        %{assigns: %{entry: %{host: host}, active_tab: "mcp"}} = socket
      ) do
    {:noreply, assign(socket, proxy_choices: HostAgentProxy.host_choices(host))}
  end

  def handle_info({:setting_changed, _key, _value}, socket), do: {:noreply, socket}

  @impl true
  def handle_event(
        "save_host_proxy_exceptions",
        %{"proxy" => params},
        %{assigns: %{entry: %{host: host}, active_tab: "mcp"}} = socket
      ) do
    case HostAgentProxy.set_disabled_for_host(host, Map.get(params, "disabled", [])) do
      {:ok, updated} ->
        Backplane.Admin.Audit.record("host_agent.mcp_proxy.update", "host_agent", updated.id)

        AgentMcpServers.request_reload(updated.id)
        {:noreply, load_show(socket, updated.id, "mcp")}

      {:error, _reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("errors", "Unable to save MCP selection. Review the available servers.")
         )}
    end
  end

  def handle_event(
        "save_host_mcp",
        %{"mcp" => params},
        %{assigns: %{entry: %{host: host}, active_tab: "mcp"}} = socket
      ) do
    case AgentMcpServers.select_for_host(host, Map.get(params, "selection", [])) do
      {:ok, host} ->
        Backplane.Admin.Audit.record("host_agent.mcp.update", "host_agent", host.id)

        AgentMcpServers.request_reload(host.id)
        {:noreply, load_show(socket, host.id, "mcp")}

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

  def handle_event("select_agents", params, %{assigns: %{live_action: :index}} = socket) do
    %{selected_agents: selected, eligible_agents: eligible} = socket.assigns

    ids =
      case params do
        %{"id" => id} -> MapSet.intersection(eligible, MapSet.new([id]))
        _ -> eligible
      end

    if syncing?(socket.assigns.agent_syncs) do
      {:noreply, socket}
    else
      selected =
        if MapSet.subset?(ids, selected),
          do: MapSet.difference(selected, ids),
          else: MapSet.union(selected, ids)

      {:noreply, assign(socket, selected_agents: selected, confirm_sync: false)}
    end
  end

  def handle_event("sync_selected_agents", _, %{assigns: %{live_action: :index}} = socket) do
    available =
      not syncing?(socket.assigns.agent_syncs) and MapSet.size(socket.assigns.selected_agents) > 0

    {:noreply, assign(socket, confirm_sync: available)}
  end

  def handle_event("cancel", _, %{assigns: %{live_action: :index}} = socket),
    do: {:noreply, assign(socket, confirm_sync: false)}

  def handle_event("confirm_sync_selected_agents", _, %{assigns: %{live_action: :index}} = socket) do
    socket = refresh_agents(socket)
    ids = socket.assigns.selected_agents

    if socket.assigns.confirm_sync do
      socket = assign(socket, confirm_sync: false, agent_syncs: Map.new(ids, &{&1, :pending}))

      {:noreply,
       Enum.reduce(ids, socket, fn id, socket ->
         start_async(socket, {:sync_skills, id}, fn ->
           AgentManage.skill_action_request(id, %{"operation" => "sync"})
         end)
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("refresh_grid", _params, %{assigns: %{live_action: :index}} = socket),
    do: {:noreply, refresh_agents(socket)}

  def handle_event(
        "refresh_grid",
        _params,
        %{assigns: %{active_tab: "auth", entry: entry}} = socket
      ) do
    case AgentManage.get_agent(entry.host.id) do
      {:ok, current} -> {:noreply, assign(socket, entry: current)}
      {:error, :not_found} -> {:noreply, load_show(socket, nil, "auth")}
    end
  end

  def handle_event("refresh_grid", _params, %{assigns: %{active_tab: "plugin"}} = socket),
    do: {:noreply, refresh_plugin_statuses(socket)}

  def handle_event("refresh_grid", _params, socket), do: {:noreply, socket}

  def handle_event("refresh_plugins", _params, socket),
    do: {:noreply, refresh_plugin_statuses(socket)}

  def handle_event(
        "open_plugin_install",
        _params,
        %{assigns: %{active_tab: "plugin"}} = socket
      ),
      do: {:noreply, assign(socket, :plugin_modal, :install)}

  def handle_event(
        "open_plugin_config",
        _params,
        %{assigns: %{active_tab: "plugin"}} = socket
      ),
      do: {:noreply, assign(socket, :plugin_modal, :config)}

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

  def handle_event(
        "repair_plugin",
        %{"runtime" => "hermes"},
        %{assigns: %{entry: %{status: :online, host: host}, plugin_repairing: nil}} = socket
      ) do
    row = Enum.find(socket.assigns.plugin_statuses, &(&1["runtime"] == "hermes"))

    if repairable_plugin?(row) do
      {:noreply,
       socket
       |> assign(plugin_repairing: host.id, plugin_error: nil, plugin_result: nil)
       |> start_async({:repair_plugin, host.id}, fn ->
         AgentPlugins.repair_on_host(host.id, "hermes")
       end)}
    else
      {:noreply, assign(socket, plugin_error: plugin_error(:repair_requires_upgrade))}
    end
  end

  def handle_event("repair_plugin", _params, socket), do: {:noreply, socket}

  def handle_event(
        "open_rename",
        _params,
        %{assigns: %{entry: %{host: host}, active_tab: "overview"}} = socket
      ) do
    {:noreply, assign(socket, rename_name: host.name, rename_error: nil)}
  end

  def handle_event("cancel", _params, %{assigns: %{plugin_modal: :config}} = socket),
    do: {:noreply, assign(socket, :plugin_modal, nil)}

  def handle_event("cancel", _params, %{assigns: %{active_tab: "auth"}} = socket),
    do: {:noreply, assign(socket, token_name: nil, token_error: nil)}

  def handle_event("cancel", _params, socket), do: {:noreply, close_rename(socket)}

  def handle_event(
        "rename_agent",
        %{"agent" => %{"name" => name}},
        %{assigns: %{entry: entry, rename_name: draft}} = socket
      )
      when is_binary(name) and is_binary(draft) do
    case Hosts.update_agent(entry.host, %{"name" => String.trim(name)}) do
      {:ok, host} ->
        Backplane.Admin.Audit.record("host_agent.update", "host_agent", host.id)

        {:noreply,
         socket
         |> close_rename()
         |> load_show(host.id, socket.assigns.active_tab)}

      {:error, changeset} ->
        {:noreply, assign(socket, rename_name: name, rename_error: changeset_summary(changeset))}
    end
  end

  def handle_event(event, _params, socket) when event in ["open_rename", "rename_agent"],
    do: {:noreply, socket}

  def handle_event(
        "open_token_modal",
        _,
        %{assigns: %{active_tab: "auth", entry: entry}} = socket
      ) do
    {:noreply, assign(socket, token_name: default_token_name(entry.host), token_error: nil)}
  end

  def handle_event(
        "create_token",
        %{"token" => params},
        %{assigns: %{active_tab: "auth", entry: entry}} = socket
      ) do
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
         |> assign(
           token_name: nil,
           token_error: nil,
           revealed_token: %{token_id: auth_token.id, value: token}
         )
         |> load_show(entry.host.id, socket.assigns.active_tab)}

      {:error, changeset} ->
        {:noreply,
         assign(socket, token_name: params["name"], token_error: changeset_summary(changeset))}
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
  def handle_async({:sync_skills, id}, result, socket) do
    outcome =
      case result do
        {:ok, {:ok, %{"failed" => 0, "conflicts" => 0}}} -> :success
        {:ok, {:ok, %{"failed" => 0}}} -> :conflict
        {:ok, {:error, :busy}} -> :busy
        _ -> :failed
      end

    socket = update(socket, :agent_syncs, &Map.put(&1, id, outcome))

    socket =
      if outcome == :success,
        do: update(socket, :selected_agents, &MapSet.delete(&1, id)),
        else: socket

    {:noreply, socket}
  end

  def handle_async({:repair_plugin, host_id}, result, socket) do
    if socket.assigns.entry && socket.assigns.entry.host.id == host_id do
      socket = assign(socket, :plugin_repairing, nil)

      case result do
        {:ok, {:ok, %{"valid" => true} = status}} ->
          Backplane.Admin.Audit.record("host_agent.repair_plugin", "host_agent", host_id)

          {:noreply,
           assign(socket,
             plugin_statuses: merge_plugin_status(socket.assigns.plugin_statuses, status),
             plugin_result: plugin_action_message(status, "repaired"),
             plugin_error: nil
           )}

        {:ok, {:error, reason}} ->
          {:noreply, assign(socket, plugin_error: plugin_error(reason))}

        _ ->
          {:noreply, assign(socket, plugin_error: plugin_error(:repair_unconfirmed))}
      end
    else
      {:noreply, assign(socket, :plugin_repairing, nil)}
    end
  end

  defp syncing?(syncs), do: Enum.any?(syncs, fn {_, state} -> state == :pending end)

  defp sync_label(:pending), do: dgettext("admin", "Syncing skills from cloud…")
  defp sync_label(:success), do: dgettext("admin", "Cloud sync complete.")
  defp sync_label(:conflict), do: dgettext("admin", "Local skills with the same name were kept.")
  defp sync_label(:busy), do: dgettext("admin", "Agent busy. Try again later.")
  defp sync_label(:failed), do: dgettext("admin", "Skill sync failed or unconfirmed.")

  @impl true
  def render(%{live_action: :show} = assigns) do
    ~H"""
    <div>
      <.host_agent_details host={@entry.host} online={@entry.status == :online} active={@active_tab}>
        <.overview_tab :if={@active_tab == "overview"} entry={@entry} />
        <.auth_tab
          :if={@active_tab == "auth"}
          entry={@entry}
          token_name={@token_name}
          error={@token_error}
          revealed_token={@revealed_token}
        />
        <.config_tab :if={@active_tab == "config"} entry={@entry} section={@config_section} />
        <.mcp_tab :if={@active_tab == "mcp"} mcp_choices={@mcp_choices} proxy_choices={@proxy_choices} />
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
          statuses={@plugin_statuses}
          result={@plugin_result}
          error={@plugin_error}
          online={@entry.status == :online}
          repairing={@plugin_repairing != nil}
        />
        <.status_tab :if={@active_tab == "status"} entry={@entry} now={@status_now} />
        <.danger_tab :if={@active_tab == "danger"} entry={@entry} />
      </.host_agent_details>
      <.live_component
        :if={@active_tab == "plugin" and @plugin_modal == :install}
        module={Backplane.Admin.HostPluginInstallComponent}
        id="host-plugin-install-modal"
        host_id={@entry.host.id}
        online={@entry.status == :online}
        runtime_options={memory_runtime_options()}
      />
      <.plugin_config_modal :if={@active_tab == "plugin" and @plugin_modal == :config} entry={@entry} />
      <.rename_modal :if={@rename_name != nil} name={@rename_name} error={@rename_error} />
      <.delete_agent_modal
        :if={@delete_modal_open}
        entry={@entry}
        error={@delete_error}
      />
    </div>
    """
  end

  def render(assigns) do
    count = MapSet.size(assigns.selected_agents)
    total = MapSet.size(assigns.eligible_agents)

    state =
      cond do
        count == 0 -> "false"
        count == total -> "true"
        true -> "mixed"
      end

    assigns = assign(assigns, syncing: syncing?(assigns.agent_syncs), selection_state: state)

    ~H"""
    <div>
      <div class="mb-6">
        <h1 class="text-2xl font-bold">{dgettext("navigation", "Host Agent Management")}</h1>
        <p class="mt-1 text-sm text-on-surface-variant">
          {dgettext("admin", "Durable host agents, their cached manager state, and the latest live connection metadata.")}
        </p>
      </div>

      <.token_notice :if={@generated_token} generated_token={@generated_token} />

      <.enhance_data_grid id="host-agents-grid" class="overflow-x-auto" show_empty selected_count={MapSet.size(@selected_agents)}>
        <:toolbar>
          <.dm_tooltip :let={attrs} content={dgettext("admin", "Sync skills from cloud")} position="bottom">
            <.dm_btn {attrs} id="sync-selected-agents" type="button" variant="ghost" size="xs" shape="circle"
              aria-label={dgettext("admin", "Sync skills on selected agents")} disabled={@syncing or @selection_state == "false"}
              aria-haspopup="dialog" phx-click={JS.push("sync_selected_agents") |> JS.push_focus()}>
              <.dm_icon name="ui:sync" class={["size-4", @syncing && "animate-spin"]} />
            </.dm_btn>
          </.dm_tooltip>
          <.dm_tooltip :let={attrs} content={dgettext("admin", "Add Agent")} position="bottom">
            <.dm_btn {attrs} id="open-agent-modal" type="button" variant="primary" size="xs" shape="square"
              aria-label={dgettext("admin", "Add Agent")} phx-click="open_agent_modal">
              <.dm_icon name="ui:add" class="size-4" />
            </.dm_btn>
          </.dm_tooltip>
        </:toolbar>
        <table id="host-agents-table" class="min-w-full text-sm">
          <thead class="bg-surface-container-high text-on-surface">
            <tr>
              <th scope="col" class="px-3 py-2 text-center">
                <input id="select-all-agents" type="checkbox" class="checkbox checkbox-sm" phx-hook="SkillConfigSelection"
                  aria-label={dgettext("admin", "Select all agents available for skill sync")} aria-checked={@selection_state}
                  checked={@selection_state == "true"} disabled={@syncing or MapSet.size(@eligible_agents) == 0}
                  phx-click="select_agents" />
              </th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Name")}</th>
              <th data-filter-options={JSON.encode!(enum_options(Enum.map(~w(online offline)a, &{&1, status_label(&1)})))} scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Status")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Connect IP")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Agent Version")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Last Connected")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Last Sync")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold"
                data-filter-options={JSON.encode!(enum_options(Enum.map(~w(pending success conflict busy failed)a, &{&1, sync_label(&1)})))}>
                {dgettext("admin", "Sync result")}
              </th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Actions")}</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-outline-variant">
            <tr :for={entry <- @agents} class="hover:bg-surface-container-high">
              <td class="px-3 py-2 text-center">
                <input type="checkbox" class="checkbox checkbox-sm" id={"select-agent-#{entry.host.id}"}
                  aria-label={dgettext("admin", "Select %{name}", name: entry.host.name)}
                  disabled={@syncing or not MapSet.member?(@eligible_agents, entry.host.id)}
                  checked={MapSet.member?(@selected_agents, entry.host.id)}
                  phx-click="select_agents" phx-value-id={entry.host.id} />
              </td>
              <td class="px-3 py-2 align-top">
                <span class="font-medium">{entry.host.name}</span>
              </td>
              <td class="px-3 py-2 align-top">
                <.dm_badge data-grid-value={entry.status} variant={status_variant(entry.status)} size="sm">
                  {status_label(entry.status)}
                </.dm_badge>
              </td>
              <td class="px-3 py-2 align-top">{entry.connect_ip || "-"}</td>
              <td class="px-3 py-2 align-top">{agent_version(entry)}</td>
              <td class="px-3 py-2 align-top">{relative_time(entry.connected_at)}</td>
              <td class="px-3 py-2 align-top">{relative_time(entry.last_sync)}</td>
              <td class="px-3 py-2 align-top" data-grid-value={@agent_syncs[entry.host.id]}>
                <div :if={@agent_syncs[entry.host.id]} role="status"
                  class={["text-xs", @agent_syncs[entry.host.id] in [:failed, :busy, :conflict] && "text-error"]}>
                  {sync_label(@agent_syncs[entry.host.id])}
                </div>
              </td>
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
                    <.dm_icon name="ui:eye" class="w-4 h-4" />
                  </.dm_btn>
                </.dm_tooltip>
              </td>
            </tr>
          </tbody>
        </table>
      </.enhance_data_grid>

      <.dm_modal :if={@confirm_sync} id="host-agent-sync-modal" phx-hook="OpenAIServiceModal"
        phx-remove={JS.dispatch("click", to: "#host-agent-sync-modal .dialog-close") |> JS.pop_focus()}
        close_label={dgettext("common", "Close")}>
        <:title>{dgettext("admin", "Sync skills from cloud")}</:title>
        <:body class="space-y-3">
          <p>{dngettext("admin", "Sync cloud skills to this agent?", "Sync cloud skills to these %{count} agents?", MapSet.size(@selected_agents))}</p>
          <ul class="max-h-60 list-disc overflow-y-auto pl-5">
            <li :for={entry <- @agents} :if={MapSet.member?(@selected_agents, entry.host.id)} class="wrap-anywhere">
              {entry.host.name}
            </li>
          </ul>
        </:body>
        <:footer>
          <.dm_btn type="button" variant="ghost" autofocus phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
          <.dm_btn type="button" id="confirm-sync-selected-agents" variant="primary"
            phx-click="confirm_sync_selected_agents" phx-disable-with={dgettext("admin", "Syncing…")}>
            {dgettext("admin", "Sync skills")}
          </.dm_btn>
        </:footer>
      </.dm_modal>
      <.agent_modal :if={@agent_modal_open} error={@create_error} />
    </div>
    """
  end

  defp refresh_plugin_statuses(socket) do
    case AgentPlugins.list(socket.assigns.entry) do
      {:ok, statuses} ->
        assign(socket,
          plugin_statuses: statuses,
          plugin_result: dgettext("admin", "Plugin status refreshed"),
          plugin_error: nil
        )

      {:error, reason} ->
        assign(socket, plugin_result: nil, plugin_error: plugin_error(reason))
    end
  end

  defp refresh_agents(socket) do
    agents = AgentManage.list_agents()

    eligible =
      for %{status: :online, skill_controls_supported: true, host: host} <- agents,
          into: MapSet.new(),
          do: host.id

    selected = MapSet.intersection(socket.assigns.selected_agents, eligible)

    assign(socket,
      agents: agents,
      eligible_agents: eligible,
      confirm_sync: socket.assigns.confirm_sync and selected == socket.assigns.selected_agents,
      selected_agents: selected
    )
  end

  defp load_index(socket) do
    assign(refresh_agents(socket),
      current_path: "/system/host-agents",
      entry: nil,
      active_tab: "overview",
      agent_modal_open: false,
      create_error: nil,
      token_error: nil,
      rename_name: nil,
      rename_error: nil,
      delete_error: nil,
      delete_modal_open: false,
      generated_token: socket.assigns.generated_token,
      revealed_token: nil,
      plugin_modal: nil,
      plugin_statuses: [],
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
              if(active_tab == "mcp", do: AgentMcpServers.choices(entry.host), else: []),
            proxy_choices:
              if(active_tab == "mcp", do: HostAgentProxy.host_choices(entry.host), else: []),
            agent_modal_open: false,
            create_error: nil,
            delete_modal_open: socket.assigns.delete_modal_open
          )

        if redirect? do
          path =
            if active_tab == "config",
              do: config_path(entry.host.id, socket.assigns.config_section),
              else: ~p"/system/host-agents/#{entry.host.id}/#{active_tab}"

          push_patch(socket, to: path)
        else
          socket
        end

      _ ->
        load_show(socket, nil, tab)
    end
  end

  defp normalize_tab("sync"), do: {"status", true}
  defp normalize_tab("desired"), do: {"config", true}
  defp normalize_tab(tab) when tab in @tab_ids, do: {tab, false}
  defp normalize_tab(_tab), do: {@default_tab, true}

  defp config_section(%{"tab" => "desired"}), do: "desired"

  defp config_section(%{"tab" => "config", "section" => section})
       when section in @config_sections,
       do: section

  defp config_section(_params), do: "file"

  defp config_path(id, "file"), do: ~p"/system/host-agents/#{id}/config"
  defp config_path(id, section), do: ~p"/system/host-agents/#{id}/config?#{%{section: section}}"

  defp status_clock(%{assigns: %{status_timer: nil}} = socket, true) do
    if connected?(socket) do
      {:ok, timer} = :timer.send_interval(5_000, :status_tick)
      assign(socket, status_timer: timer, status_now: DateTime.utc_now())
    else
      socket
    end
  end

  defp status_clock(%{assigns: %{status_timer: timer}} = socket, false) when not is_nil(timer) do
    :timer.cancel(timer)
    assign(socket, :status_timer, nil)
  end

  defp status_clock(socket, _active), do: socket

  defp normalize_agent_params(params) do
    params
    |> Map.update("name", "", &String.trim/1)
  end

  defp normalize_token_params(params) do
    Map.update(params, "name", "", &String.trim/1)
  end

  defp close_rename(socket), do: assign(socket, rename_name: nil, rename_error: nil)

  defp overview_tab(assigns) do
    ~H"""
    <.dm_card variant="bordered">
      <:title>{dgettext("admin", "Overview")}</:title>
      <dl class="grid grid-cols-1 gap-4 text-sm sm:grid-cols-2">
        <div class="min-w-0">
          <dt class="font-medium">{dgettext("common", "Name")}</dt>
          <dd class="flex items-center gap-2 text-on-surface-variant">
            <span id="host-agent-overview-name" class="min-w-0 wrap-anywhere">{@entry.host.name}</span>
            <.dm_tooltip :let={attrs} content={dgettext("admin", "Edit name")} position="bottom">
              <.dm_btn {attrs} id="edit-host-agent-name" type="button" variant="outline" size="xs" shape="circle"
                aria-label={dgettext("admin", "Edit host agent name")} aria-haspopup="dialog"
                phx-click={JS.push("open_rename") |> JS.push_focus()}>
                <.dm_icon name="ui:edit" class="size-4" />
              </.dm_btn>
            </.dm_tooltip>
          </dd>
        </div>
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
    """
  end

  defp rename_modal(assigns) do
    ~H"""
    <.dm_modal id="host-agent-rename-modal" phx-hook="OpenAIServiceModal"
      phx-remove={JS.dispatch("click", to: "#host-agent-rename-modal .dialog-close") |> JS.pop_focus()}
      close_label={dgettext("common", "Close")}>
      <:title>{dgettext("admin", "Edit host agent name")}</:title>
      <:body>
        <.form for={%{}} id="agent-name-form" phx-submit="rename_agent">
          <.dm_input id="agent-name" name="agent[name]" label={dgettext("common", "Name")}
            value={@name} errors={List.wrap(@error)} autofocus required />
        </.form>
      </:body>
      <:footer>
        <.dm_btn type="button" variant="ghost" phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
        <.dm_btn type="submit" form="agent-name-form" variant="primary" phx-disable-with={dgettext("common", "Saving...")}>
          {dgettext("common", "Save")}
        </.dm_btn>
      </:footer>
    </.dm_modal>
    """
  end

  defp auth_tab(assigns) do
    ~H"""
    <div class="space-y-6">
      <.token_notice :if={@revealed_token} generated_token={%{value: @revealed_token.value}} />

      <.dm_card variant="bordered">
        <:title>{dgettext("user", "Auth Tokens")}</:title>
        <p :if={@error && is_nil(@token_name)} class="mb-3 text-sm text-error">{@error}</p>

        <.enhance_data_grid id="agent-auth-grid" show_empty class="overflow-x-auto"
          columns={[%{id: "name", expand: true}, %{id: "actions"}]}>
          <:toolbar>
            <.dm_tooltip :let={attrs} content={dgettext("user", "Create Token")} position="bottom">
              <.dm_btn {attrs} id="open-agent-token-modal" type="button" variant="primary" shape="square" size="xs"
                aria-label={dgettext("user", "Create Token")} aria-haspopup="dialog"
                phx-click={JS.push("open_token_modal") |> JS.push_focus()}>
                <.dm_icon name="ui:add" class="size-4" />
              </.dm_btn>
            </.dm_tooltip>
          </:toolbar>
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
                        <.dm_icon name="ui:eye" class="w-4 h-4" />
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
                        <.dm_icon name="ui:block" class="w-4 h-4" />
                      </.dm_btn>
                    </.dm_tooltip>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </.enhance_data_grid>
        <p :if={@entry.tokens == []} class="mt-3 text-sm text-on-surface-variant">
          {dgettext("user", "No tokens assigned.")}
        </p>
      </.dm_card>

      <.dm_modal :if={@token_name} id="agent-token-modal" phx-hook="OpenAIServiceModal"
        phx-remove={JS.pop_focus()} close_label={dgettext("common", "Close")}>
        <:title>{dgettext("user", "Create Token")}</:title>
        <:body>
          <.form for={%{}} id="create-agent-token-form" phx-submit="create_token">
            <.dm_input id="token-name" name="token[name]" label={dgettext("common", "Name")}
              value={@token_name} errors={List.wrap(@error)} autofocus />
          </.form>
        </:body>
        <:footer>
          <.dm_btn type="button" variant="ghost" phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
          <.dm_btn type="submit" form="create-agent-token-form" variant="primary" phx-disable-with={dgettext("common", "Saving...")}>
            {dgettext("user", "Create Token")}
          </.dm_btn>
        </:footer>
      </.dm_modal>
    </div>
    """
  end

  defp mcp_tab(assigns) do
    ~H"""
    <.dm_settings_list id="host-mcp-settings">
      <.form for={%{}} as={:mcp} id="host-mcp-selection" phx-change="save_host_mcp" phx-auto-recover="ignore">
        <input type="hidden" name="mcp[present]" value="true" />
        <.dm_settings_section
          id="host-mcp-servers"
          title={dgettext("admin", "Hosted MCP")}
          description={dgettext("admin", "Changes save automatically. Connected agents reload MCP settings. Chrome DevTools also requires local CDP configuration.")}
        >
          <.dm_settings_tile :for={server <- @mcp_choices} title={server.name} description={"#{server.prefix}::"}>
            <.dm_badge :if={!server.enabled} variant="warning" size="sm">{dgettext("admin", "Disabled in catalog")}</.dm_badge>
            <label class="flex min-h-9 min-w-9 cursor-pointer items-center justify-end">
              <input
                id={"host-mcp-#{server.id}"}
                class="checkbox checkbox-sm"
                type="checkbox"
                name="mcp[selection][]"
                value={server.id}
                checked={server.selected}
              />
              <span class="sr-only">{dgettext("admin", "Enable %{name} on this host", name: server.name)} ({server.prefix}::)</span>
            </label>
          </.dm_settings_tile>
          <.dm_settings_link_tile navigate={~p"/mcp/agent"} title={dgettext("admin", "Manage hosted MCP")} />
        </.dm_settings_section>
      </.form>

      <.form for={%{}} as={:proxy} id="host-proxied-mcp-selection" phx-change="save_host_proxy_exceptions" phx-auto-recover="ignore">
        <input type="hidden" name="proxy[present]" value="true" />
        <.dm_settings_section
          id="host-proxy-exceptions"
          title={dgettext("admin", "Proxied MCP")}
          description={if @proxy_choices == [],
            do: dgettext("admin", "No proxied MCP servers are enabled globally."),
            else: dgettext("admin", "Check a server to disable it on this host. Changes save automatically.")}
        >
          <.dm_settings_tile :for={server <- @proxy_choices} title={server.name} description={"#{server.prefix}::"}>
            <.dm_badge :if={!server.proxied} variant="neutral" size="sm">{dgettext("admin", "Disabled globally")}</.dm_badge>
            <label class="flex min-h-9 cursor-pointer items-center gap-2">
              {dgettext("admin", "Disable on this host")}
              <span class="sr-only">{server.name} ({server.prefix}::)</span>
              <input
                type="checkbox"
                class="checkbox checkbox-sm"
                name="proxy[disabled][]"
                value={server.id}
                checked={server.disabled_for_host}
              />
            </label>
          </.dm_settings_tile>
          <.dm_settings_link_tile navigate={~p"/mcp/agent/proxied"} title={dgettext("admin", "Manage global proxied MCPs")} />
        </.dm_settings_section>
      </.form>
    </.dm_settings_list>
    """
  end

  defp config_tab(assigns) do
    ~H"""
    <div class="space-y-4">
      <nav id="host-config-tabs" aria-label={dgettext("admin", "Host configuration sections")} class="tabs tabs-lifted flex-wrap">
        <.link
          :for={{section, label} <- config_sections()}
          id={"host-config-tab-#{section}"}
          patch={config_path(@entry.host.id, section)}
          aria-current={if @section == section, do: "page"}
          class={["tab", @section == section && "tab-active"]}
        >
          {label}
        </.link>
      </nav>

      <div id="host-config-file-panel" hidden={@section != "file"}>
        <.live_component
          module={Backplane.Admin.HostConfigFileComponent}
          id={"host-config-file-#{@entry.host.id}"}
          host_id={@entry.host.id}
          active={@section == "file"}
          online={@entry.status == :online}
          supported={Map.get(@entry, :config_file_supported, false)}
        />
      </div>

      <.dm_card :if={@section == "setup"} variant="bordered">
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

      <.dm_card :if={@section == "reported"} variant="bordered">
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

      <.desired_tab :if={@section == "desired"} entry={@entry} />
    </div>
    """
  end

  defp config_sections do
    [
      {"file", dgettext("admin", "Configuration file")},
      {"setup", dgettext("admin", "Setup Example")},
      {"reported", dgettext("admin", "Reported Config")},
      {"desired", dgettext("admin", "Desired State")}
    ]
  end

  defp plugin_tab(assigns) do
    rows =
      for %{"plugin" => "memory", "installed" => true} = status <- assigns.statuses,
          do: status

    assigns = assign(assigns, :plugin_rows, Enum.sort_by(rows, & &1["runtime"]))

    ~H"""
    <div class="space-y-6">
      <.dm_card variant="bordered">
        <:title>{dgettext("admin", "Memory Installations")}</:title>
        <div class="mb-4 flex flex-wrap justify-end gap-2">
          <.dm_btn id="refresh-plugin-status" type="button" size="sm" variant="outline"
            phx-click="refresh_plugins" phx-disable-with={dgettext("admin", "Refreshing…")}>
            {dgettext("common", "Refresh")}
          </.dm_btn>
          <.dm_btn id="open-plugin-config" type="button" size="sm" variant="outline"
            phx-click={JS.push("open_plugin_config") |> JS.push_focus()}>
            {dgettext("admin", "Plugin Config")}
          </.dm_btn>
          <.dm_btn id="open-plugin-install" type="button" size="sm" variant="primary"
            phx-click={JS.push("open_plugin_install") |> JS.push_focus()}>
            {dgettext("admin", "Install")}
          </.dm_btn>
        </div>

        <p :if={@result} class="mb-3 text-sm text-success">{@result}</p>
        <p :if={@error} class="mb-3 text-sm text-error">{@error}</p>

        <.enhance_data_grid id="host-agent-plugins-grid" class="overflow-x-auto">
          <table id="host-agent-plugins-table" class="min-w-full text-sm">
            <thead class="bg-surface-container-high text-on-surface">
              <tr>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Plugin")}</th>
                <th data-filter-options={JSON.encode!(enum_options(memory_runtime_options()))} scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Runtime")}</th>
                <th data-filter-options={JSON.encode!(enum_options([dgettext("admin", "Installed"), dgettext("admin", "Invalid")]))} scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Status")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Target")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Next steps")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Actions")}</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-outline-variant">
              <tr :if={@plugin_rows == []} id="host-plugin-installations-empty">
                <td colspan="6" class="px-3 py-4 text-center text-on-surface-variant">
                  {dgettext("admin", "No Memory installations to display.")}
                </td>
              </tr>
              <tr :for={row <- @plugin_rows} id={"installed-plugin-#{row["runtime"]}"}>
                <td class="px-3 py-2 align-top font-medium">{row["name"]}</td>
                <td data-grid-value={row["runtime"]} class="px-3 py-2 align-top">{runtime_label(row["runtime"])}</td>
                <td class="px-3 py-2 align-top">
                  <.dm_badge variant={plugin_status_variant(row)} size="sm">
                    {plugin_status_label(row)}
                  </.dm_badge>
                  <.plugin_integrity row={row} />
                </td>
                <td class="px-3 py-2 align-top">
                  <code class="text-xs break-all">{row["target_path"]}</code>
                </td>
                <td class="px-3 py-2 align-top">
                  <code :for={step <- next_steps(row)} class="block text-xs break-all">{step}</code>
                </td>
                <td class="px-3 py-2 align-top">
                  <.dm_tooltip :if={repairable_plugin?(row)} :let={attrs} content={dgettext("admin", "Restore missing files")} position="bottom">
                    <.dm_btn {attrs} id={"repair-plugin-#{row["runtime"]}"} type="button" size="xs" shape="circle" variant="ghost"
                      aria-label={dgettext("admin", "Repair %{runtime} Memory files", runtime: runtime_label(row["runtime"]))}
                      phx-click="repair_plugin" phx-value-runtime={row["runtime"]} disabled={!@online or @repairing}>
                      <.dm_icon name="ui:refresh" class="h-4 w-4" />
                    </.dm_btn>
                  </.dm_tooltip>
                  <form id={"remove-plugin-#{row["runtime"]}"} phx-submit="remove_plugin">
                    <input type="hidden" name="plugin[plugin]" value={row["plugin"]} />
                    <input type="hidden" name="plugin[runtime]" value={row["runtime"]} />
                    <.dm_btn type="submit" size="xs" variant="outline">
                      {dgettext("admin", "Remove")}
                    </.dm_btn>
                  </form>
                </td>
              </tr>
            </tbody>
          </table>
        </.enhance_data_grid>
      </.dm_card>

      <p :if={@repairing} id="plugin-repair-pending" role="status" class="text-sm">{dgettext("admin", "Restoring missing Memory files…")}</p>

    </div>
    """
  end

  defp plugin_config_modal(assigns) do
    ~H"""
    <.dm_modal id="host-plugin-config-modal" size="lg" phx-hook="OpenAIServiceModal"
      phx-remove={JS.dispatch("click", to: "#host-plugin-config-modal .dialog-close") |> JS.pop_focus()}
      close_label={dgettext("common", "Close")}>
      <:title>{dgettext("admin", "Plugin Config")}</:title>
      <:body>
        <dl class="mb-4 grid grid-cols-1 gap-4 text-sm sm:grid-cols-2">
          <div>
            <dt class="font-medium">{dgettext("admin", "Local MCP Endpoint")}</dt>
            <dd class="text-on-surface-variant break-all">{plugin_endpoint(@entry)}</dd>
          </div>
          <div>
            <dt class="font-medium">{dgettext("admin", "Tool Prefix")}</dt>
            <dd class="text-on-surface-variant">host_agent</dd>
          </div>
        </dl>
        <pre class="whitespace-pre-wrap break-all rounded-md bg-surface-container-high p-4 text-xs"><code>{plugin_example(@entry)}</code></pre>
      </:body>
    </.dm_modal>
    """
  end

  defp desired_tab(assigns) do
    assigns = assign(assigns, desired: desired_state(assigns.entry))

    ~H"""
    <.dm_card id="host-config-desired-state" variant="bordered">
      <:title>{dgettext("admin", "Desired State")}</:title>
      <pre class="overflow-x-auto rounded-md bg-surface-container-high p-4 text-xs"><code>{json(@desired)}</code></pre>
    </.dm_card>
    """
  end

  defp status_tab(assigns) do
    heartbeat = heartbeat_state(assigns.entry, assigns.now)

    assigns =
      assign(assigns,
        heartbeat: heartbeat,
        rtt: assigns.entry.runtime[:channel_rtt_ms],
        plugins: assigns.entry.runtime[:plugins],
        mcp: assigns.entry.runtime[:mcp],
        inventory: assigns.entry.skill_inventory
      )

    ~H"""
    <div class="grid grid-cols-1 gap-6 wrap-anywhere md:grid-cols-2">
      <.dm_card id="host-connection-status" variant="bordered">
        <:title>{dgettext("admin", "Host connection")}</:title>
        <dl class="space-y-3 text-sm">
          <div>
            <dt class="font-medium">{dgettext("admin", "Heartbeat")}</dt>
            <dd><.dm_badge variant={status_variant(@heartbeat)} size="sm">{status_label(@heartbeat)}</.dm_badge></dd>
          </div>
          <div>
            <dt class="font-medium">{dgettext("admin", "Last heartbeat")}</dt>
            <dd class="text-on-surface-variant">
              <time :if={@entry.last_heartbeat_at} datetime={report_timestamp(@entry.last_heartbeat_at)}>
                {relative_time(@entry.last_heartbeat_at, @now)} · {report_timestamp(@entry.last_heartbeat_at)}
              </time>
              <span :if={is_nil(@entry.last_heartbeat_at)}>{dgettext("admin", "Not reported")}</span>
            </dd>
          </div>
          <div>
            <dt class="font-medium">{dgettext("admin", "Last round-trip latency")}</dt>
            <dd id="host-channel-rtt" class="text-on-surface-variant">
              {if is_integer(@rtt) and @heartbeat in [:received, :delayed],
                do: dgettext("admin", "%{milliseconds} ms", milliseconds: @rtt),
                else: dgettext("admin", "Unavailable")}
            </dd>
          </div>
        </dl>
      </.dm_card>

      <.dm_card id="host-plugin-status" variant="bordered">
        <:title>{dgettext("admin", "Packaged host integrations")}</:title>
        <p class="text-sm text-on-surface-variant">
          {dgettext("admin", "Backplane Memory is managed on this host. For registry packages, see")}
          <.link class="link" navigate={~p"/plugins/installations"}>{dgettext("admin", "Managed installations")}</.link>.
        </p>
        <.report_notice report={@plugins} stale={@heartbeat != :received} />
        <p :if={@plugins == []} class="text-sm">{dgettext("admin", "No packaged plugins reported.")}</p>
        <div :for={{plugin, rows} <- Enum.group_by(@plugins || [], & &1["plugin"])} class="space-y-2 text-sm">
          <h3 class="font-semibold">{if plugin == "memory", do: "Backplane Memory", else: plugin}</h3>
          <dl class="space-y-1">
            <div :for={row <- rows} class="flex flex-wrap items-center justify-between gap-2">
              <dt>{runtime_label(row["runtime"])}</dt>
              <dd class="min-w-0"><.dm_badge variant={plugin_status_variant(row)} size="sm">{plugin_status_label(row)}</.dm_badge><.plugin_integrity row={row} /></dd>
            </div>
          </dl>
        </div>
      </.dm_card>

      <.dm_card id="host-skills-status" variant="bordered">
        <:title>{dgettext("navigation", "Skills")}</:title>
        <.report_notice report={@inventory} stale={@entry.status != :online or @heartbeat == :delayed or stale_report?(@entry.skill_inventory_reported_at, @entry.connected_at)} />
        <p :if={get_in(@inventory, ["truncated"])} class="text-sm text-warning">{dgettext("admin", "Counts are partial because the host inventory reached its reporting limit.")}</p>
        <p :if={get_in(@inventory, ["directories"]) == []} class="text-sm">{dgettext("admin", "No skill directories reported.")}</p>
        <dl :if={@inventory} class="space-y-3 text-sm">
          <div :for={directory <- @inventory["directories"]}>
            <dt class="font-mono text-xs">{directory["path"]}</dt>
            <dd class="text-on-surface-variant">{skill_directory_status(directory)}</dd>
          </div>
        </dl>
      </.dm_card>

      <.dm_card id="host-mcp-status" variant="bordered">
        <:title>{dgettext("admin", "MCP")}</:title>
        <.report_notice report={@mcp} stale={@heartbeat != :received} />
        <dl :if={@mcp} class="space-y-3 text-sm">
          <div>
            <dt class="font-medium">{dgettext("admin", "Native services")}</dt>
            <dd class="text-on-surface-variant">{if @mcp["native"] == [], do: dgettext("common", "None"), else: Enum.join(@mcp["native"], ", ")}</dd>
          </div>
          <div>
            <dt class="font-medium">{dgettext("admin", "Server connections")}</dt>
            <dd :if={@mcp["servers"] == []} class="text-on-surface-variant">{dgettext("common", "None")}</dd>
            <dd :for={server <- @mcp["servers"]} class="mt-1 flex flex-wrap items-center justify-between gap-2">
              <span>{server["prefix"]}</span>
              <.dm_badge variant={status_variant(server["status"])} size="sm">{status_label(server["status"])}</.dm_badge>
            </dd>
          </div>
        </dl>
        <p :if={get_in(@mcp, ["truncated"])} class="text-sm text-warning">{dgettext("admin", "The MCP report reached its reporting limit.")}</p>
      </.dm_card>

      <div id="host-memory-health"><.memory_health entry={@entry} /></div>
      <.dm_card variant="bordered">
        <:title>{dgettext("admin", "Sync")}</:title>
        <dl class="space-y-3 text-sm">
          <div>
            <dt class="font-medium">{dgettext("admin", "Last Sync")}</dt>
            <dd class="text-on-surface-variant">{relative_time(@entry.last_sync, @now)}</dd>
          </div>
          <div>
            <dt class="font-medium">{dgettext("admin", "Last Error")}</dt>
            <dd class="text-on-surface-variant">{@entry.last_error || "-"}</dd>
          </div>
        </dl>
      </.dm_card>

    </div>
    """
  end

  defp report_notice(assigns) do
    ~H"""
    <p :if={is_nil(@report)} class="text-sm text-on-surface-variant">{dgettext("admin", "Not reported")}</p>
    <p :if={not is_nil(@report) and @stale} class="mb-2 text-sm text-warning">{dgettext("admin", "Last known report")}</p>
    """
  end

  defp heartbeat_state(%{status: :offline}, _now), do: :offline

  defp heartbeat_state(entry, now) do
    interval = get_in(entry.config, ["agent", "interval_ms"])

    cond do
      is_nil(entry.last_heartbeat_at) or
          stale_report?(entry.last_heartbeat_at, entry.connected_at) ->
        :awaiting_heartbeat

      is_integer(interval) and interval > 0 and
          DateTime.diff(now, entry.last_heartbeat_at, :millisecond) > 2 * interval ->
        :delayed

      true ->
        :received
    end
  end

  defp skill_directory_status(%{"status" => "available", "skills" => skills}) do
    managed = Enum.count(skills, & &1["managed"])

    dgettext("admin", "%{managed} managed · %{local} local",
      managed: managed,
      local: length(skills) - managed
    )
  end

  defp skill_directory_status(%{"status" => "missing"}),
    do: dgettext("admin", "Directory missing")

  defp skill_directory_status(_), do: dgettext("admin", "Unavailable")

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
      stale_report?(Map.get(entry, :config_reported_at), entry.connected_at)
  end

  defp stale_report?(reported_at, %DateTime{} = connected_at),
    do: is_nil(reported_at) or DateTime.compare(reported_at, connected_at) == :lt

  defp stale_report?(_reported_at, _connected_at), do: false

  defp report_stale?(entry),
    do: entry.status != :online or stale_report?(entry.last_heartbeat_at, entry.connected_at)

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
      wire_format: etf_v1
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

  defp memory_runtime_options do
    for %{"plugin" => "memory", "runtimes" => runtimes} <- AgentPlugins.packaged_plugins(),
        runtime <- runtimes,
        do: {runtime, runtime_label(runtime)}
  end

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

  defp repairable_plugin?(%{
         "runtime" => "hermes",
         "installed" => true,
         "valid" => false,
         "repair_supported" => true
       }),
       do: true

  defp repairable_plugin?(_), do: false

  defp plugin_integrity(assigns) do
    files =
      List.wrap(assigns.row["missing_files"])
      |> Enum.filter(
        &(&1 in ~w(README.md plugin.yaml __init__.py capture.py context.py delivery.py INSTRUCTIONS.md))
      )
      |> Enum.uniq()
      |> Enum.take(7)

    assigns = assign(assigns, :files, files)

    ~H"""
    <div :if={@row["runtime"] == "hermes" and @row["installed"] == true and @row["valid"] == false} class="mt-1 max-w-sm space-y-1 text-xs text-warning">
      <p :if={@files != []}>{dgettext("admin", "Missing package files")}</p>
      <code :for={file <- @files} class="block break-all">{file}</code>
      <p :if={is_nil(@row["repair_supported"])}>{dgettext("admin", "Update this Host Agent and refresh to inspect and repair missing package files.")}</p>
      <p :if={@row["repair_supported"] == false}>{dgettext("admin", "Check the installation directory on the host. Its contents could not be verified for repair.")}</p>
      <p :if={@row["repair_supported"] == true}>{dgettext("admin", "Repair restores missing files and keeps existing files. Restart Hermes after repair.")}</p>
    </div>
    """
  end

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

        "repaired" ->
          dgettext("admin", "%{name} %{runtime} repaired", name: name, runtime: runtime)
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

  defp plugin_error(:repair_requires_upgrade),
    do: dgettext("errors", "Update this Host Agent and refresh before repairing Memory files.")

  defp plugin_error(:repair_unconfirmed),
    do:
      dgettext("errors", "The Host Agent did not confirm the repair. Refresh the plugin status.")

  defp plugin_error(":unexpected_target_contents"),
    do: dgettext("errors", "This directory is not a recognized Backplane Memory installation.")

  defp plugin_error("{:unknown_tool," <> _), do: plugin_error(:repair_requires_upgrade)
  defp plugin_error("{:unknown_method," <> _), do: plugin_error(:repair_requires_upgrade)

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
  defp status_label(:received), do: dgettext("admin", "Received")
  defp status_label(:delayed), do: dgettext("admin", "Delayed")
  defp status_label(:awaiting_heartbeat), do: dgettext("admin", "Awaiting heartbeat")
  defp status_label("online"), do: dgettext("admin", "Online")
  defp status_label("offline"), do: dgettext("admin", "Offline")

  defp status_label(status) when is_atom(status),
    do: status |> Atom.to_string() |> String.capitalize()

  defp status_label(status) when is_binary(status), do: String.capitalize(status)
  defp status_label(_status), do: dgettext("admin", "Unknown")

  defp status_variant(:online), do: "success"
  defp status_variant(:received), do: "success"
  defp status_variant(:delayed), do: "warning"
  defp status_variant(:offline), do: "neutral"
  defp status_variant("online"), do: "success"
  defp status_variant("connected"), do: "success"
  defp status_variant("ready"), do: "success"
  defp status_variant("unavailable"), do: "warning"
  defp status_variant("installed"), do: "success"
  defp status_variant("failed"), do: "error"
  defp status_variant("error"), do: "error"
  defp status_variant(_status), do: "info"

  defp relative_time(datetime, now \\ DateTime.utc_now())
  defp relative_time(nil, _now), do: dgettext("admin", "Never")

  defp relative_time(datetime, now) do
    diff = max(DateTime.diff(now, datetime, :second), 0)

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
