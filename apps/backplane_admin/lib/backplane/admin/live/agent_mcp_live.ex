defmodule Backplane.Admin.AgentMcpLive do
  @moduledoc """
  Manages hosted MCP servers and per-host access to proxied Backplane MCP servers.
  """
  use Backplane.Admin, :live_view

  alias Backplane.MCP.HostAgentProxy
  alias Backplane.Skills.{AgentManage, AgentMcpServer, AgentMcpServers, Host, Hosts}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      AgentManage.subscribe()
      AgentMcpServers.subscribe()
    end

    {:ok,
     assign(socket,
       current_path: "/mcp/agent",
       builtins: [],
       mcp_servers: [],
       connections: [],
       hosts: [],
       proxy_host: nil,
       proxied_servers: [],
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

  defp apply_action(socket, :proxied, params) do
    hosts = Hosts.list_hosts()
    host = Enum.find(hosts, List.first(hosts), &(&1.id == params["host"]))

    assign(socket,
      editing: nil,
      form: nil,
      hosts: hosts,
      proxy_host: host,
      proxied_servers: HostAgentProxy.catalog()
    )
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
  def handle_info(:agents_changed, socket) do
    {:noreply, assign(socket, connections: load_connections())}
  end

  def handle_info(:agent_mcp_servers_changed, socket) do
    {:noreply,
     assign(socket, builtins: AgentMcpServers.builtins(), mcp_servers: load_mcp_servers())}
  end

  # ── Events ──────────────────────────────────────────────────────────────────

  @impl true
  def handle_event("cancel", _params, socket) do
    {:noreply, push_patch(socket, to: ~p"/mcp/agent")}
  end

  def handle_event("select_proxy_host", %{"host" => %{"id" => id}}, socket) do
    {:noreply, push_patch(socket, to: ~p"/mcp/agent/proxied?#{%{host: id}}")}
  end

  def handle_event(
        "save_proxied_mcp",
        %{"proxied" => params},
        %{assigns: %{live_action: :proxied, proxy_host: %Host{} = host}} = socket
      ) do
    case HostAgentProxy.configure(host, Map.get(params, "selection", [])) do
      {:ok, updated} ->
        Backplane.Admin.Audit.record("host_agent.mcp_proxy.update", "host_agent", updated.id)

        {:noreply,
         socket
         |> assign(proxy_host: updated, proxied_servers: HostAgentProxy.catalog())
         |> put_flash(:info, dgettext("admin", "Proxied MCP selection saved"))}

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
      connections: load_connections(),
      hosts: load_hosts()
    )
  end

  defp load_mcp_servers do
    safe_call(fn -> AgentMcpServers.list() end, [])
  end

  defp load_connections do
    safe_call(fn -> AgentManage.list_connected() end, [])
  end

  defp load_hosts do
    safe_call(fn -> Hosts.list_hosts() end, [])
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
    do: Map.new(struct.__schema__(:fields), fn field -> {field, Map.get(data, field)} end)

  defp stringify_keys(params) do
    Map.new(params, fn {key, value} -> {to_string(key), value} end)
  end

  defp changeset_errors(%Ecto.Changeset{action: nil}), do: []
  defp changeset_errors(%Ecto.Changeset{errors: errors}), do: errors

  defp prepare_params(params) do
    params
    |> Map.take(~w(name prefix transport host_id url command args env))
    |> Map.put("args", parse_args(params["args"]))
    |> Map.put("env", parse_env(params["env"]))
    |> then(fn p ->
      case p["host_id"] do
        "" -> Map.put(p, "host_id", nil)
        _ -> p
      end
    end)
  end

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

  defp host_name_for(nil, _hosts), do: dgettext("admin", "All Agents")

  defp host_name_for(host_id, hosts) do
    case Enum.find(hosts, &(&1.id == host_id)) do
      %{name: name} -> name
      _ -> dgettext("common", "Unknown")
    end
  end

  defp host_options(hosts) do
    [{"", dgettext("admin", "All Agents (global)")}] ++
      Enum.map(hosts, fn h -> {h.id, h.name} end)
  end

  defp agent_version(%{runtime: %{agent_version: version}}) when is_binary(version), do: version
  defp agent_version(_), do: "—"

  defp agent_status(%{runtime: %{status: status}}) when is_binary(status), do: status
  defp agent_status(_), do: "connected"

  defp status_variant("online"), do: "success"
  defp status_variant("connected"), do: "success"
  defp status_variant("installed"), do: "success"
  defp status_variant("failed"), do: "error"
  defp status_variant("error"), do: "error"
  defp status_variant(_), do: "info"

  defp targets_list(%{runtime: %{targets: targets}}) when is_list(targets), do: targets
  defp targets_list(%{config: %{"targets" => targets}}) when is_list(targets), do: targets
  defp targets_list(_), do: []

  defp target_name(%{"name" => name}), do: name
  defp target_name(%{name: name}), do: name
  defp target_name(name) when is_binary(name), do: name
  defp target_name(_), do: dgettext("admin", "unnamed")

  defp target_runtime(%{"runtime" => runtime}), do: runtime
  defp target_runtime(%{runtime: runtime}) when is_binary(runtime), do: runtime
  defp target_runtime(_), do: nil

  defp target_enabled?(%{"enabled" => enabled}), do: enabled != false
  defp target_enabled?(%{enabled: enabled}), do: enabled != false
  defp target_enabled?(_), do: true

  defp relative_time(nil), do: "—"

  defp relative_time(datetime) do
    diff = DateTime.diff(DateTime.utc_now(), datetime, :second)

    cond do
      diff < 60 -> dgettext("common", "%{count}s ago", count: diff)
      diff < 3600 -> dgettext("common", "%{count}m ago", count: div(diff, 60))
      diff < 86_400 -> dgettext("common", "%{count}h ago", count: div(diff, 3600))
      true -> dgettext("common", "%{count}d ago", count: div(diff, 86_400))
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
      <div class="mb-6 flex flex-wrap items-start justify-between gap-3">
        <div>
          <h1 class="text-3xl font-bold">{dgettext("admin", "Host Agent MCP")}</h1>
          <p class="mt-1 text-sm text-on-surface-variant">
            {dgettext("admin", "Host agents provide selected tools at their /mcp endpoint.")}
            <.link navigate={~p"/system/host-agents"} class="text-primary underline">
              {dgettext("admin", "Manage host agents")}
            </.link>
          </p>
        </div>
        <.dm_btn :if={@live_action != :proxied} patch={~p"/mcp/agent/new"} variant="primary" size="sm" phx-click={JS.push_focus()}>{dgettext("admin", "Add MCP Server")}</.dm_btn>
      </div>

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
    ~H"""
    <section class="space-y-4">
      <p class="text-sm text-on-surface-variant">
        {dgettext("admin", "Choose which Backplane MCP servers each host agent forwards to Backplane.")}
      </p>
      <p :if={@hosts == []} class="text-sm text-on-surface-variant">{dgettext("admin", "Create a host agent to configure proxied MCP servers.")}</p>
      <.form :if={@proxy_host} for={%{}} as={:host} id="proxied-mcp-host" phx-change="select_proxy_host" class="max-w-md">
        <.dm_select
          id="proxied-mcp-host-id"
          name="host[id]"
          label={dgettext("admin", "Host Agent")}
          value={@proxy_host.id}
          options={Enum.map(@hosts, &{&1.id, &1.name})}
        />
      </.form>
      <p :if={@proxy_host && @proxied_servers == []} class="text-sm text-on-surface-variant">
        {dgettext("admin", "No Backplane MCP servers are available.")}
      </p>
      <.form :if={@proxy_host && @proxied_servers != []} for={%{}} as={:proxied} id="proxied-mcp-selection" phx-submit="save_proxied_mcp" class="space-y-4">
        <input type="hidden" name="proxied[present]" value="true" />
        <fieldset class="space-y-2">
          <legend class="sr-only">{dgettext("admin", "Backplane MCP servers")}</legend>
          <div :for={server <- @proxied_servers} class="flex flex-wrap items-center gap-2 text-sm">
            <label class="flex min-w-0 flex-wrap items-center gap-2">
              <input
                type="checkbox"
                class="checkbox checkbox-sm"
                name="proxied[selection][]"
                value={server.id}
                checked={server.id in @proxy_host.mcp_proxy_selection}
              />
              {server.name}
              <span :if={server.name != server.prefix} class="break-all font-mono text-xs text-on-surface-variant">{server.prefix}::</span>
            </label>
            <.dm_badge variant="info" size="sm">
              {if server.kind == :managed, do: dgettext("admin", "Managed"), else: dgettext("admin", "Upstream")}
            </.dm_badge>
            <.dm_badge :if={!server.enabled} variant="warning" size="sm">{dgettext("common", "Disabled")}</.dm_badge>
          </div>
        </fieldset>
        <.dm_btn type="submit" variant="primary" size="sm" phx-disable-with={dgettext("common", "Saving...")}>
          {dgettext("admin", "Save MCP selection")}
        </.dm_btn>
      </.form>
    </section>
    """
  end

  defp index_view(assigns) do
    ~H"""
    <div>
      <section class="mb-8">
        <div class="overflow-x-auto">
          <table id="host-agent-mcp-catalog" class="min-w-full text-sm">
            <thead class="bg-surface-container-high text-on-surface">
              <tr>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Name")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Prefix")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Transport")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Available to")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Status")}</th>
                <th scope="col" class="px-3 py-2 text-right font-semibold">{dgettext("common", "Actions")}</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-outline-variant">
              <tr :for={server <- @builtins} id={"host-mcp-catalog-#{server.prefix}"} class="hover:bg-surface-container-high">
                <td class="px-3 py-1.5 font-medium">{server.name}</td>
                <td class="px-3 py-1.5 font-mono text-xs">{server.prefix}::</td>
                <td class="px-3 py-1.5">
                  <.dm_badge variant="info">{dgettext("admin", "Built-in")}</.dm_badge>
                </td>
                <td class="px-3 py-1.5">{dgettext("admin", "All Agents")}</td>
                <td class="px-3 py-1.5">
                  <.dm_badge variant={if server.enabled, do: "success", else: "ghost"} size="sm">
                    {if server.enabled, do: dgettext("common", "Enabled"), else: dgettext("common", "Disabled")}
                  </.dm_badge>
                </td>
                <td class="px-3 py-1.5 text-right">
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
                      <.dm_mdi name={if server.enabled, do: "pause", else: "play"} class="w-4 h-4" />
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
                  <.dm_badge variant="neutral" size="sm">
                    {host_name_for(server.host_id, @hosts)}
                  </.dm_badge>
                </td>
                <td class="px-3 py-1.5 align-middle">
                  <.dm_badge
                    variant={if server.enabled, do: "success", else: "ghost"}
                    size="sm"
                  >
                    {if server.enabled,
                      do: dgettext("common", "Enabled"),
                      else: dgettext("common", "Disabled")}
                  </.dm_badge>
                </td>
                <td class="px-3 py-1.5 align-middle text-right">
                  <div class="flex items-center justify-end gap-1">
                    <.dm_tooltip :let={tooltip_attrs} content={dgettext("common", "Edit")} position="bottom">
                      <.dm_btn {tooltip_attrs}
                        patch={~p"/mcp/agent/#{server.id}/edit"}
                        phx-click={JS.push_focus()}
                        size="xs"
                        shape="circle"
                        variant="outline"
                        aria-label={dgettext("admin", "Edit %{name} MCP server", name: server.name)}
                      >
                        <.dm_mdi name="pencil" class="w-4 h-4" />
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
                        <.dm_mdi
                          name={if server.enabled, do: "pause", else: "play"}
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
                        <.dm_mdi name="delete" class="w-4 h-4" />
                      </.dm_btn>
                    </.dm_tooltip>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <%!-- Section 2: Connected Agents --%>
      <section class="mb-8">
        <h2 class="text-lg font-semibold mb-3">{dgettext("admin", "Connected Agents")}</h2>

        <div :if={@connections == []} class="text-sm text-on-surface-variant">
          {dgettext("admin", "No host agents currently connected.")}
          <.link navigate={~p"/system/host-agents"} class="text-primary underline">
            {dgettext("admin", "Manage host agents →")}
          </.link>
        </div>

        <div :if={@connections != []} class="overflow-x-auto">
          <table class="min-w-full text-sm">
            <thead class="bg-surface-container-high text-on-surface">
              <tr>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Name")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Status")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Version")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Connected")}</th>
                <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Targets")}</th>
                <th scope="col" class="px-3 py-2 text-right font-semibold">{dgettext("common", "Actions")}</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-outline-variant">
              <%= for conn <- @connections do %>
                <tr class="hover:bg-surface-container-high">
                  <td class="px-3 py-1.5 align-middle">
                    <div class="flex items-center gap-2">
                      <.dm_mdi name="robot" class="admin-sidebar-icon" />
                      <span class="font-medium">{conn.host.name}</span>
                    </div>
                  </td>
                  <td class="px-3 py-1.5 align-middle">
                    <.dm_badge variant={status_variant(agent_status(conn))} size="sm">
                      {agent_status(conn)}
                    </.dm_badge>
                  </td>
                  <td class="px-3 py-1.5 align-middle">
                    <span class="text-xs text-on-surface-variant">v{agent_version(conn)}</span>
                  </td>
                  <td class="px-3 py-1.5 align-middle">
                    <span class="text-xs text-on-surface-variant">
                      {relative_time(conn.connected_at)}
                    </span>
                  </td>
                  <td class="px-3 py-1.5 align-middle">
                    <span class="text-xs text-on-surface-variant">
                      {dngettext(
                        "admin",
                        "%{count} target",
                        "%{count} targets",
                        length(targets_list(conn))
                      )}
                    </span>
                  </td>
                  <td class="px-3 py-1.5 align-middle text-right">
                    <.dm_tooltip :let={tooltip_attrs} content={dgettext("admin", "Configure MCP")} position="bottom">
                      <.dm_btn
                        {tooltip_attrs}
                        id={"configure-mcp-#{conn.host.id}"}
                        navigate={~p"/system/host-agents/#{conn.host.id}/config"}
                        size="xs"
                        shape="circle"
                        variant="outline"
                        aria-label={dgettext("admin", "Configure MCP for %{name}", name: conn.host.name)}
                      >
                        <.dm_mdi name="cog" class="w-4 h-4" />
                      </.dm_btn>
                    </.dm_tooltip>
                  </td>
                </tr>
                <tr :if={targets_list(conn) != []} class="bg-surface-container">
                  <td colspan="6" class="px-3 py-2">
                    <h4 class="text-xs font-medium text-on-surface-variant mb-2">{dgettext("admin", "MCP Targets")}</h4>
                    <div class="overflow-x-auto">
                      <table class="min-w-full text-sm">
                        <thead class="bg-surface-container-high text-on-surface">
                          <tr>
                            <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Name")}</th>
                            <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Runtime")}</th>
                            <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Status")}</th>
                          </tr>
                        </thead>
                        <tbody class="divide-y divide-outline-variant">
                          <tr :for={target <- targets_list(conn)} class="hover:bg-surface-container-high">
                            <td class="px-3 py-1.5 align-middle">
                              <span class="font-medium">{target_name(target)}</span>
                            </td>
                            <td class="px-3 py-1.5 align-middle text-on-surface-variant">
                              {target_runtime(target) || "—"}
                            </td>
                            <td class="px-3 py-1.5 align-middle">
                              <.dm_badge
                                variant={if target_enabled?(target), do: "success", else: "error"}
                                size="sm"
                              >
                                {if target_enabled?(target),
                                  do: dgettext("common", "Enabled"),
                                  else: dgettext("common", "Disabled")}
                              </.dm_badge>
                            </td>
                          </tr>
                        </tbody>
                      </table>
                    </div>
                  </td>
                </tr>
              <% end %>
            </tbody>
          </table>
        </div>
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
            <div>
              <.dm_select
                id="server-host"
                name="agent_mcp_server[host_id]"
                label={dgettext("admin", "Available to")}
                options={host_options(@hosts)}
                value={@form[:host_id].value || ""}
              />
              <.form_error field={@form[:host_id]} />
            </div>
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
