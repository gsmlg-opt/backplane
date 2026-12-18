defmodule Backplane.Admin.AgentMcpLive do
  @moduledoc """
  Manages hosted MCP servers and global forwarding of Backplane MCP servers.
  """
  use Backplane.Admin, :live_view

  alias Backplane.MCP.HostAgentProxy
  alias Backplane.Settings
  alias Backplane.Skills.{AgentMcpServer, AgentMcpServers, Hosts}

  @proxy_setting HostAgentProxy.setting_key()

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      AgentMcpServers.subscribe()
      Settings.subscribe()
    end

    {:ok,
     assign(socket,
       current_path: "/mcp/agent",
       builtins: [],
       mcp_servers: [],
       hosts: [],
       proxied_servers: [],
       proxied_selection: MapSet.new(),
       editing: nil,
       form: nil
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(editing: nil, form: nil)
    |> load_all()
  end

  defp apply_action(socket, :new, _params) do
    changeset = AgentMcpServers.change(%AgentMcpServer{}, %{transport: "http"})

    socket
    |> assign(editing: :new, form: server_form(changeset))
    |> load_all()
  end

  defp apply_action(socket, :proxied, _params) do
    socket
    |> assign(editing: nil, form: nil, proxied_selection: MapSet.new())
    |> load_proxied()
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    case safe_call(fn -> AgentMcpServers.get!(id) end, nil) do
      nil ->
        socket
        |> put_flash(:error, dgettext("errors", "MCP server not found"))
        |> push_patch(to: ~p"/mcp/agent")

      server ->
        changeset = AgentMcpServers.change(server, %{})

        socket
        |> assign(editing: server, form: server_form(changeset))
        |> load_all()
    end
  end

  # ── PubSub ──────────────────────────────────────────────────────────────────

  @impl true
  def handle_info(:agent_mcp_servers_changed, socket) do
    {:noreply,
     assign(socket, builtins: AgentMcpServers.builtins(), mcp_servers: load_mcp_servers())}
  end

  def handle_info(
        {:setting_changed, @proxy_setting, _},
        %{assigns: %{live_action: :proxied}} = socket
      ) do
    {:noreply, load_proxied(socket)}
  end

  def handle_info({:setting_changed, _key, _value}, socket), do: {:noreply, socket}

  # ── Events ──────────────────────────────────────────────────────────────────

  @impl true
  def handle_event("refresh_grid", _params, %{assigns: %{live_action: :proxied}} = socket),
    do: {:noreply, load_proxied(socket)}

  def handle_event("refresh_grid", _params, socket), do: {:noreply, load_all(socket)}

  def handle_event("cancel", _params, socket) do
    {:noreply, push_patch(socket, to: ~p"/mcp/agent")}
  end

  def handle_event("select_all_proxied", _params, %{assigns: %{live_action: :proxied}} = socket) do
    ids = MapSet.new(socket.assigns.proxied_servers, & &1.id)
    selected = if socket.assigns.proxied_selection == ids, do: MapSet.new(), else: ids
    {:noreply, assign(socket, proxied_selection: selected)}
  end

  def handle_event(
        "select_proxied",
        %{"id" => id},
        %{assigns: %{live_action: :proxied, proxied_selection: selected}} = socket
      ) do
    selected =
      cond do
        MapSet.member?(selected, id) -> MapSet.delete(selected, id)
        Enum.any?(socket.assigns.proxied_servers, &(&1.id == id)) -> MapSet.put(selected, id)
        true -> selected
      end

    {:noreply, assign(socket, proxied_selection: selected)}
  end

  def handle_event(
        "update_proxied_mcp",
        %{"proxied" => %{"operation" => operation} = params},
        %{assigns: %{live_action: :proxied}} = socket
      )
      when operation in ["enable", "disable"] do
    ids = Map.get(params, "selection", [])

    case HostAgentProxy.set_enabled(ids, operation == "enable") do
      :ok ->
        Enum.each(ids, fn id ->
          Backplane.Admin.Audit.record("host_agent.mcp_proxy.#{operation}", "mcp_source", id)
        end)

        {:noreply,
         socket
         |> load_proxied()
         |> put_flash(:info, dgettext("admin", "Proxied MCPs updated"))}

      {:error, _reason} when ids == [] ->
        {:noreply,
         put_flash(socket, :error, dgettext("admin", "Select at least one MCP server."))}

      {:error, _reason} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("errors", "Unable to save MCP selection. Review the available servers.")
         )}
    end
  end

  def handle_event("set_builtin", %{"prefix" => prefix, "enabled" => enabled}, socket)
      when enabled in ["true", "false"] do
    case AgentMcpServers.set_builtin_enabled(prefix, enabled == "true") do
      :ok ->
        Backplane.Admin.Audit.record("agent_mcp_server.toggle", "agent_mcp_server", prefix)
        {:noreply, assign(socket, builtins: AgentMcpServers.builtins())}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Failed to update MCP server"))}
    end
  end

  def handle_event("validate", %{"agent_mcp_server" => params}, socket) do
    params = prepare_params(params)

    changeset =
      case socket.assigns.editing do
        :new -> AgentMcpServers.change(%AgentMcpServer{}, params)
        %AgentMcpServer{} = s -> AgentMcpServers.change(s, params)
      end

    {:noreply, assign(socket, form: server_form(Map.put(changeset, :action, :validate)))}
  end

  def handle_event("save", %{"agent_mcp_server" => params}, socket) do
    params = prepare_params(params)

    case socket.assigns.editing do
      :new ->
        case AgentMcpServers.create(params) do
          {:ok, created} ->
            Backplane.Admin.Audit.record(
              "agent_mcp_server.create",
              "agent_mcp_server",
              created.id
            )

            {:noreply,
             socket
             |> put_flash(:info, dgettext("admin", "MCP server created"))
             |> push_patch(to: ~p"/mcp/agent")}

          {:error, changeset} ->
            {:noreply, assign(socket, form: server_form(changeset))}
        end

      %AgentMcpServer{} = server ->
        case AgentMcpServers.update(server, params) do
          {:ok, _} ->
            Backplane.Admin.Audit.record("agent_mcp_server.update", "agent_mcp_server", server.id)

            {:noreply,
             socket
             |> put_flash(:info, dgettext("admin", "MCP server updated"))
             |> push_patch(to: ~p"/mcp/agent")}

          {:error, changeset} ->
            {:noreply, assign(socket, form: server_form(changeset))}
        end
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    server = AgentMcpServers.get!(id)

    case AgentMcpServers.delete(server) do
      {:ok, _} ->
        Backplane.Admin.Audit.record("agent_mcp_server.delete", "agent_mcp_server", server.id)

        {:noreply,
         socket |> put_flash(:info, dgettext("admin", "MCP server deleted")) |> load_all()}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Failed to delete MCP server"))}
    end
  end

  def handle_event("toggle_server", %{"id" => id}, socket) do
    server = AgentMcpServers.get!(id)

    case AgentMcpServers.update(server, %{enabled: !server.enabled}) do
      {:ok, updated} ->
        Backplane.Admin.Audit.record("agent_mcp_server.toggle", "agent_mcp_server", updated.id)

        msg =
          if updated.enabled,
            do: dgettext("admin", "MCP server enabled"),
            else: dgettext("admin", "MCP server disabled")

        {:noreply, socket |> put_flash(:info, msg) |> load_all()}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Failed to update MCP server"))}
    end
  end

  # ── Data loading ────────────────────────────────────────────────────────────

  defp load_all(socket) do
    assign(socket,
      builtins: AgentMcpServers.builtins(),
      mcp_servers: load_mcp_servers(),
      hosts: load_hosts()
    )
  end

  defp load_mcp_servers do
    safe_call(fn -> AgentMcpServers.list() end, [])
  end

  defp load_hosts do
    safe_call(fn -> Hosts.list_hosts() end, [])
  end

  defp load_proxied(socket) do
    servers = HostAgentProxy.catalog()
    selected = MapSet.intersection(socket.assigns.proxied_selection, MapSet.new(servers, & &1.id))
    assign(socket, proxied_servers: servers, proxied_selection: selected)
  end

  # ── Helpers ─────────────────────────────────────────────────────────────────

  defp safe_call(fun, default) do
    fun.()
  rescue
    _ -> default
  end

  defp server_form(%Ecto.Changeset{} = changeset) do
    changeset
    |> changeset_params()
    |> to_form(
      as: :agent_mcp_server,
      errors: changeset_errors(changeset),
      action: changeset.action
    )
  end

  defp changeset_params(%Ecto.Changeset{data: data, changes: changes, params: params}) do
    data
    |> schema_fields()
    |> stringify_keys()
    |> Map.merge(stringify_keys(params || %{}))
    |> Map.merge(stringify_keys(changes))
  end

  defp schema_fields(%struct{} = data),
    do:
      Map.new(struct.__schema__(:fields) ++ [:host_ids], fn field ->
        {field, Map.get(data, field)}
      end)

  defp stringify_keys(params) do
    Map.new(params, fn {key, value} -> {to_string(key), value} end)
  end

  defp changeset_errors(%Ecto.Changeset{action: nil}), do: []
  defp changeset_errors(%Ecto.Changeset{errors: errors}), do: errors

  defp prepare_params(params) do
    params
    |> Map.take(~w(name prefix transport global host_ids url command args env))
    |> Map.put("args", parse_args(params["args"]))
    |> Map.put("env", parse_env(params["env"]))
    |> normalize_scope()
  end

  defp normalize_scope(%{"global" => global} = params) do
    global = global in [true, "true"]
    ids = if global, do: [], else: Map.get(params, "host_ids", [])
    Map.merge(params, %{"global" => global, "host_ids" => ids})
  end

  defp normalize_scope(params), do: params

  defp parse_args(nil), do: []
  defp parse_args(""), do: []

  defp parse_args(val) when is_binary(val) do
    val |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  defp parse_args(val) when is_list(val), do: val

  defp parse_env(nil), do: %{}
  defp parse_env(""), do: %{}

  defp parse_env(val) when is_binary(val) do
    case Formata.JSON.decode(val) do
      {:ok, map} when is_map(map) -> map
      _ -> val
    end
  end

  defp parse_env(val) when is_map(val), do: val

  defp transport_value(form) do
    Phoenix.HTML.Form.input_value(form, :transport) || "http"
  end

  defp args_display(args) when is_list(args), do: Enum.join(args, ", ")
  defp args_display(_), do: ""

  defp env_display(env) when is_map(env) and map_size(env) > 0 do
    Formata.JSON.encode!(env, pretty: true)
  rescue
    _error in [ArgumentError, Protocol.UndefinedError, ErlangError] -> "{}"
  end

  defp env_display(env) when is_binary(env), do: env
  defp env_display(_), do: ""

  defp host_name_for(host_id, hosts) do
    case Enum.find(hosts, &(&1.id == host_id)) do
      %{name: name} -> name
      _ -> dgettext("common", "Unknown")
    end
  end

  defp form_error(assigns) do
    ~H"""
    <div
      :for={msg <- Enum.map(@field.errors, &translate_error/1)}
      class="text-xs text-error mt-1"
    >
      {msg}
    </div>
    """
  end

  defp translate_error({msg, opts}) do
    Enum.reduce(opts, msg, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", fn _ -> to_string(value) end)
    end)
  end

  # ── Template ────────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <header class="mb-6 grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-3 gap-y-1">
        <h1 class="text-3xl font-bold">{dgettext("admin", "Host Agent MCP")}</h1>
        <p class="col-span-2 text-sm text-on-surface-variant">
          {dgettext("admin", "Host agents provide selected tools at their /mcp endpoint.")}
          <.link navigate={~p"/system/host-agents"} class="text-primary underline">
            {dgettext("admin", "Configure host agents")}
          </.link>
        </p>
      </header>

      <nav aria-label={dgettext("admin", "Host Agent MCP")} class="mb-6 flex flex-wrap gap-2 border-b border-outline-variant pb-2">
        <.link
          :for={{label, path, active?} <- [
            {dgettext("admin", "Hosted"), ~p"/mcp/agent", @live_action != :proxied},
            {dgettext("admin", "Proxied"), ~p"/mcp/agent/proxied", @live_action == :proxied}
          ]}
          patch={path}
          aria-current={if active?, do: "page"}
          class={[
            "rounded px-3 py-2 text-sm font-medium",
            if(active?, do: "bg-primary text-on-primary", else: "text-on-surface-variant hover:bg-surface-container-high")
          ]}
        >{label}</.link>
      </nav>

      <%= if @live_action == :proxied do %>
        {proxied_view(assigns)}
      <% else %>
        {index_view(assigns)}
        {if @editing, do: form_view(assigns)}
      <% end %>
    </div>
    """
  end

  defp proxied_view(assigns) do
    selection_state =
      case MapSet.size(assigns.proxied_selection) do
        0 -> "false"
        count when count == length(assigns.proxied_servers) -> "true"
        _ -> "mixed"
      end

    assigns = assign(assigns, :selection_state, selection_state)

    ~H"""
    <section class="space-y-4">
      <p class="text-sm text-on-surface-variant">
        {dgettext("admin", "Enabled servers are available through every host agent. Open a host’s MCP page to disable individual servers on that host.")}
      </p>
      <p :if={@proxied_servers == []} class="text-sm text-on-surface-variant">
        {dgettext("admin", "No Backplane MCP servers are available.")}
      </p>
      <.form for={%{}} as={:proxied} id="proxied-mcp-selection" phx-submit="update_proxied_mcp" hidden>
        <input :for={id <- @proxied_selection} type="hidden" name="proxied[selection][]" value={id} />
      </.form>
      <.enhance_data_grid :if={@proxied_servers != []} id="proxied-mcp-grid" selected_count={MapSet.size(@proxied_selection)} class="overflow-x-auto">
        <:toolbar>
          <.dm_tooltip :for={{operation, icon, label} <- [
            {"enable", "ui:enable", dgettext("admin", "Enable selected MCP servers")},
            {"disable", "ui:disable", dgettext("admin", "Disable selected MCP servers")}
          ]} :let={attrs} id={"#{operation}-proxied-selection-tip"} content={label} position="bottom">
            <.dm_btn {attrs} id={"#{operation}-proxied-selection"} type="submit" form="proxied-mcp-selection" name="proxied[operation]" value={operation}
              variant="ghost" size="xs" shape="circle" aria-label={label} disabled={MapSet.size(@proxied_selection) == 0}>
              <.dm_icon name={icon} class="size-4" />
            </.dm_btn>
          </.dm_tooltip>
        </:toolbar>
        <table id="proxied-mcp-catalog" class="min-w-full text-sm">
          <thead class="bg-surface-container-high text-on-surface">
            <tr>
              <th scope="col" class="w-12 min-w-12 max-w-12 px-3 py-2 text-center">
                <input
                  id="select-all-proxied-mcp"
                  type="checkbox"
                  class="checkbox checkbox-sm"
                  aria-label={dgettext("admin", "Select all proxied MCP servers")}
                  aria-checked={@selection_state}
                  checked={@selection_state == "true"}
                  phx-hook="SkillConfigSelection"
                  phx-click="select_all_proxied"
                />
              </th>
              <th scope="col" class="px-3 py-2 text-left">{dgettext("common", "Name")}</th>
              <th scope="col" class="px-3 py-2 text-left">{dgettext("admin", "Prefix")}</th>
              <th data-filter-options={JSON.encode!(enum_options([{:managed, dgettext("admin", "Managed")}, {:upstream, dgettext("admin", "Upstream")}]))} scope="col" class="px-3 py-2 text-left">{dgettext("admin", "Source")}</th>
              <th data-filter-options={JSON.encode!(enum_options([{"true", dgettext("admin", "Available")}, {"false", dgettext("admin", "Source unavailable")}]))} scope="col" class="px-3 py-2 text-left">{dgettext("admin", "Source availability")}</th>
              <th data-filter-options={JSON.encode!(enum_options(:enabled))} scope="col" class="px-3 py-2 text-left">{dgettext("common", "Status")}</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-outline-variant">
            <tr :for={server <- @proxied_servers} id={"proxied-#{server.id}"}>
              <td class="px-3 py-1.5 text-center">
                <input
                  type="checkbox"
                  class="checkbox checkbox-sm"
                  value={server.id}
                  checked={MapSet.member?(@proxied_selection, server.id)}
                  aria-label={dgettext("admin", "Select %{name}", name: server.name)}
                  phx-click="select_proxied"
                  phx-value-id={server.id}
                />
              </td>
              <td class="px-3 py-1.5 font-medium">{server.name}</td>
              <td class="px-3 py-1.5 font-mono text-xs">{server.prefix}::</td>
              <td class="px-3 py-1.5">
                <.dm_badge data-grid-value={server.kind} variant="info" size="sm">
                  {if server.kind == :managed, do: dgettext("admin", "Managed"), else: dgettext("admin", "Upstream")}
                </.dm_badge>
              </td>
              <td class="px-3 py-1.5" data-grid-value={to_string(server.enabled)}>
                <.dm_badge variant={if server.enabled, do: "success", else: "warning"} size="sm">
                  {if server.enabled, do: dgettext("admin", "Available"), else: dgettext("admin", "Source unavailable")}
                </.dm_badge>
              </td>
              <td class="px-3 py-1.5" data-proxied={to_string(server.proxied)} data-grid-value={to_string(server.proxied)}>
                <.dm_badge variant={if server.proxied, do: "success", else: "ghost"} size="sm">
                  {if server.proxied, do: dgettext("common", "Enabled"), else: dgettext("common", "Disabled")}
                </.dm_badge>
              </td>
            </tr>
          </tbody>
        </table>
      </.enhance_data_grid>
    </section>
    """
  end

  defp index_view(assigns) do
    ~H"""
    <div>
      <section class="mb-8">
        <.enhance_data_grid id="host-agent-mcp-grid" class="overflow-x-auto"
          columns={[%{id: "name"}, %{id: "prefix"}, %{id: "transport"}, %{id: "hosts"}, %{id: "status"}, %{id: "actions", width: 112}]}>
          <:toolbar>
            <.dm_tooltip :let={attrs} content={dgettext("admin", "Add MCP Server")} position="bottom">
              <.dm_btn {attrs} id="add-host-mcp" patch={~p"/mcp/agent/new"} variant="primary" shape="square" size="xs"
                aria-label={dgettext("admin", "Add MCP Server")} phx-click={JS.push_focus()}>
                <.dm_icon name="ui:add" class="size-4" />
              </.dm_btn>
            </.dm_tooltip>
          </:toolbar>
          <table id="host-agent-mcp-catalog" class="min-w-full text-sm">
            <thead class="bg-surface-container-high text-on-surface">
              <tr>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Name")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Prefix")}</th>
                <th data-filter-options={JSON.encode!(enum_options([{"builtin", dgettext("admin", "Built-in")}, "http", "stdio"]))} scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Transport")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Available to")}</th>
                <th data-filter-options={JSON.encode!(enum_options(:enabled))} scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Status")}</th>
                <th scope="col" class="px-3 py-2 text-center font-semibold">{dgettext("common", "Actions")}</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-outline-variant">
              <tr :for={server <- @builtins} id={"host-mcp-catalog-#{server.prefix}"} class="hover:bg-surface-container-high">
                <td class="px-3 py-1.5 font-medium">{server.name}</td>
                <td class="px-3 py-1.5 font-mono text-xs">{server.prefix}::</td>
                <td class="px-3 py-1.5">
                  <.dm_badge data-grid-value="builtin" variant="info">{dgettext("admin", "Built-in")}</.dm_badge>
                </td>
                <td class="px-3 py-1.5">{dgettext("admin", "All Agents")}</td>
                <td class="px-3 py-1.5">
                  <.dm_badge data-grid-value={to_string(server.enabled)} variant={if server.enabled, do: "success", else: "ghost"} size="sm">
                    {if server.enabled, do: dgettext("common", "Enabled"), else: dgettext("common", "Disabled")}
                  </.dm_badge>
                </td>
                <td class="px-3 py-1.5 text-center">
                  <.dm_tooltip :let={tooltip_attrs} content={if server.enabled, do: dgettext("common", "Disable"), else: dgettext("common", "Enable")} position="bottom">
                    <.dm_btn
                      {tooltip_attrs}
                      id={"toggle-host-mcp-#{server.prefix}"}
                      type="button"
                      size="xs"
                      shape="circle"
                      variant="outline"
                      aria-label={if server.enabled, do: dgettext("admin", "Disable %{name} MCP server", name: server.name), else: dgettext("admin", "Enable %{name} MCP server", name: server.name)}
                      phx-click="set_builtin"
                      phx-value-prefix={server.prefix}
                      phx-value-enabled={to_string(!server.enabled)}
                    >
                      <.dm_icon name={if server.enabled, do: "ui:disable", else: "ui:enable"} class="w-4 h-4" />
                    </.dm_btn>
                  </.dm_tooltip>
                </td>
              </tr>
              <tr :for={server <- @mcp_servers} class="hover:bg-surface-container-high">
                <td class="px-3 py-1.5 align-middle">
                  <span class="font-medium">{server.name}</span>
                </td>
                <td class="px-3 py-1.5 align-middle">
                  <span class="text-xs text-on-surface-variant font-mono">{server.prefix}::</span>
                </td>
                <td class="px-3 py-1.5 align-middle">
                  <.dm_badge variant="info">{server.transport}</.dm_badge>
                </td>
                <td class="px-3 py-1.5 align-middle">
                  <span :if={server.global}>{dgettext("admin", "All Agents")}</span>
                  <div :if={!server.global} class="flex flex-wrap gap-1">
                    <span :if={server.host_ids == []}>{dgettext("admin", "No agents")}</span>
                    <.dm_badge :for={id <- server.host_ids} variant="neutral" size="sm">
                      {host_name_for(id, @hosts)}
                    </.dm_badge>
                  </div>
                </td>
                <td class="px-3 py-1.5 align-middle">
                  <.dm_badge
                    data-grid-value={to_string(server.enabled)}
                    variant={if server.enabled, do: "success", else: "ghost"}
                    size="sm"
                  >
                    {if server.enabled,
                      do: dgettext("common", "Enabled"),
                      else: dgettext("common", "Disabled")}
                  </.dm_badge>
                </td>
                <td class="px-3 py-1.5 align-middle text-center">
                  <div class="flex items-center justify-center gap-1">
                    <.dm_tooltip :let={tooltip_attrs} content={dgettext("common", "Edit")} position="bottom">
                      <.dm_btn {tooltip_attrs}
                        patch={~p"/mcp/agent/#{server.id}/edit"}
                        phx-click={JS.push_focus()}
                        size="xs"
                        shape="circle"
                        variant="outline"
                        aria-label={dgettext("admin", "Edit %{name} MCP server", name: server.name)}
                      >
                        <.dm_icon name="ui:edit" class="w-4 h-4" />
                      </.dm_btn>
                    </.dm_tooltip>
                    <.dm_tooltip :let={tooltip_attrs} content={if server.enabled, do: dgettext("common", "Disable"), else: dgettext("common", "Enable")} position="bottom">
                      <.dm_btn {tooltip_attrs}
                        size="xs"
                        shape="circle"
                        variant={if server.enabled, do: "warning", else: "primary"}
                        aria-label={
                          if server.enabled,
                            do: dgettext("admin", "Disable %{name} MCP server", name: server.name),
                            else: dgettext("admin", "Enable %{name} MCP server", name: server.name)
                        }
                        phx-click="toggle_server"
                        phx-value-id={server.id}
                      >
                        <.dm_icon
                          name={if server.enabled, do: "ui:disable", else: "ui:enable"}
                          class="w-4 h-4"
                        />
                      </.dm_btn>
                    </.dm_tooltip>
                    <.dm_tooltip :let={tooltip_attrs} content={dgettext("common", "Delete")} position="bottom">
                      <.dm_btn {tooltip_attrs}
                        size="xs"
                        shape="circle"
                        variant="error"
                        aria-label={dgettext("admin", "Delete %{name} MCP server", name: server.name)}
                        phx-click="delete"
                        phx-value-id={server.id}
                        data-confirm={dgettext("admin", "Delete MCP server %{name}?", name: server.name)}
                      >
                        <.dm_icon name="ui:trash" class="w-4 h-4" />
                      </.dm_btn>
                    </.dm_tooltip>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </.enhance_data_grid>
      </section>
    </div>
    """
  end

  defp form_view(assigns) do
    ~H"""
    <.dm_modal id="host-mcp-catalog-modal" size="xl" phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()}>
      <:title>
        {if @editing == :new,
          do: dgettext("admin", "Add MCP Server"),
          else: dgettext("admin", "Edit %{name}", name: @editing.name)}
      </:title>
      <:body>
        <.form for={@form} id="host-mcp-catalog-form" phx-change="validate" phx-submit="save" class="space-y-4">
          <div class="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <div>
              <.dm_input
                id="server-name"
                name="agent_mcp_server[name]"
                label={dgettext("common", "Name")}
                value={@form[:name].value}
                autofocus
                placeholder={dgettext("admin", "File System")}
              />
              <.form_error field={@form[:name]} />
            </div>
            <div>
              <.dm_input
                id="server-prefix"
                name="agent_mcp_server[prefix]"
                label={dgettext("admin", "Prefix")}
                value={@form[:prefix].value}
                placeholder="fs"
              />
              <.form_error field={@form[:prefix]} />
            </div>
          </div>

          <div class="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <div>
              <.dm_select
                id="server-transport"
                name="agent_mcp_server[transport]"
                label={dgettext("admin", "Transport")}
                options={[{"http", "HTTP"}, {"stdio", "Stdio"}]}
                value={transport_value(@form)}
              />
              <.form_error field={@form[:transport]} />
            </div>
            <fieldset class="min-w-0 space-y-2">
              <legend class="text-sm font-medium">{dgettext("admin", "Available to")}</legend>
              <input type="hidden" name="agent_mcp_server[global]" value="false" />
              <label class="flex items-center gap-2">
                <input type="checkbox" class="checkbox checkbox-sm" id="server-global"
                  name="agent_mcp_server[global]" value="true" checked={@form[:global].value} />
                {dgettext("admin", "All Agents (global)")}
              </label>
              <div :if={!@form[:global].value} class="flex max-h-40 flex-wrap gap-3 overflow-y-auto">
                <label :for={host <- @hosts} class="flex items-center gap-2">
                  <input type="checkbox" class="checkbox checkbox-sm" id={"server-host-#{host.id}"}
                    name="agent_mcp_server[host_ids][]" value={host.id} checked={host.id in @form[:host_ids].value} />
                  {host.name}
                </label>
              </div>
              <.form_error field={@form[:host_ids]} />
            </fieldset>
          </div>

          <div :if={transport_value(@form) == "http"}>
            <.dm_input
              id="server-url"
              name="agent_mcp_server[url]"
              label={dgettext("admin", "URL")}
              value={@form[:url].value || ""}
              placeholder="https://example.com/mcp"
            />
            <.form_error field={@form[:url]} />
          </div>

          <div :if={transport_value(@form) == "stdio"} class="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <div>
              <.dm_input
                id="server-command"
                name="agent_mcp_server[command]"
                label={dgettext("admin", "Command")}
                value={@form[:command].value || ""}
                placeholder="/usr/bin/node"
              />
              <.form_error field={@form[:command]} />
            </div>
            <div>
              <.dm_input
                id="server-args"
                name="agent_mcp_server[args]"
                label={dgettext("admin", "Args (comma-separated)")}
                value={args_display(@form[:args].value)}
                placeholder="server.js,--port,3000"
              />
              <.form_error field={@form[:args]} />
            </div>
          </div>

          <div :if={transport_value(@form) == "stdio"}>
            <.dm_textarea
              id="server-env"
              name="agent_mcp_server[env]"
              label={dgettext("admin", "Environment Variables (JSON object, optional)")}
              rows={3}
              value={env_display(@form[:env].value)}
              placeholder={~s({"NODE_ENV": "production"})}
              class="font-mono"
            />
            <.form_error field={@form[:env]} />
          </div>

          <div class="flex gap-2 pt-2">
            <.dm_btn type="submit" variant="primary" phx-disable-with={dgettext("common", "Saving...")}>{dgettext("common", "Save")}</.dm_btn>
            <.dm_btn type="button" variant="ghost" command="close" commandfor="host-mcp-catalog-modal">{dgettext("common", "Cancel")}</.dm_btn>
          </div>
        </.form>
      </:body>
    </.dm_modal>
    """
  end
end
