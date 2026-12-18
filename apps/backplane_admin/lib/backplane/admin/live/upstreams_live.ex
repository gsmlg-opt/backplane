defmodule Backplane.Admin.UpstreamsLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.OutboundProxySelect

  alias Backplane.LLM.HostServices
  alias Backplane.McpProtocol.Protocol.Registry, as: ProtocolRegistry
  alias Backplane.Proxy.{McpUpstream, Pool, Upstreams}
  alias Backplane.PubSubBroadcaster
  alias Backplane.Settings.Credentials

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Backplane.PubSub, Upstreams.topic())
      PubSubBroadcaster.subscribe(PubSubBroadcaster.config_reloaded_topic())
    end

    {:ok,
     assign(socket,
       current_path: "/mcp/upstreams",
       loading: true,
       upstreams: [],
       runtime_status: %{},
       credential_options: [],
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
    |> load_upstreams()
  end

  defp apply_action(socket, :new, _params) do
    changeset = Upstreams.change(%McpUpstream{}, %{transport: "http", auth_scheme: "none"})

    socket
    |> assign(editing: :new, form: upstream_form(changeset))
    |> load_credentials()
    |> load_upstreams()
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    case safe_call(fn -> Upstreams.get!(id) end, nil) do
      nil ->
        socket
        |> put_flash(:error, dgettext("errors", "Upstream not found"))
        |> push_patch(to: ~p"/mcp/upstreams")

      upstream ->
        changeset = Upstreams.change(upstream, %{})

        socket
        |> assign(editing: upstream, form: upstream_form(changeset))
        |> load_credentials()
        |> load_upstreams()
    end
  end

  @impl true
  def handle_info({:upstream_config, _event, _upstream}, socket) do
    {:noreply, load_upstreams(socket)}
  end

  def handle_info({event, _}, socket)
      when event in [:connected, :disconnected, :degraded, :tools_refreshed, :reloaded] do
    {:noreply, load_upstreams(socket)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  # ── Events ──────────────────────────────────────────────────────────────────

  @impl true
  def handle_event("refresh_grid", _params, socket), do: {:noreply, load_upstreams(socket)}

  def handle_event("validate", %{"mcp_upstream" => params}, socket) do
    params = prepare_params(params)

    changeset =
      case socket.assigns.editing do
        :new -> Upstreams.change(%McpUpstream{}, params)
        %McpUpstream{} = u -> Upstreams.change(u, params)
      end

    {:noreply, assign(socket, form: upstream_form(Map.put(changeset, :action, :validate)))}
  end

  def handle_event("save", %{"mcp_upstream" => params}, socket) do
    params = prepare_params(params)

    case socket.assigns.editing do
      :new ->
        case Upstreams.create(params) do
          {:ok, upstream} ->
            Backplane.Admin.Audit.record("upstream.create", "upstream", upstream.id)

            {:noreply,
             socket
             |> put_flash(:info, dgettext("admin", "Upstream created"))
             |> push_patch(to: ~p"/mcp/upstreams")}

          {:error, changeset} ->
            {:noreply, assign(socket, form: upstream_form(changeset))}
        end

      %McpUpstream{} = upstream ->
        case Upstreams.update(upstream, params) do
          {:ok, updated} ->
            if upstream.host_service_id != updated.host_service_id, do: stop_runtime(upstream)
            Backplane.Admin.Audit.record("upstream.update", "upstream", upstream.id)

            {:noreply,
             socket
             |> put_flash(:info, dgettext("admin", "Upstream updated"))
             |> push_patch(to: ~p"/mcp/upstreams")}

          {:error, changeset} ->
            {:noreply, assign(socket, form: upstream_form(changeset))}
        end
    end
  end

  def handle_event("delete", %{"id" => id}, socket) do
    upstream = Upstreams.get!(id)

    case Upstreams.delete(upstream) do
      {:ok, _} ->
        Backplane.Admin.Audit.record("upstream.delete", "upstream", upstream.id)

        {:noreply,
         socket |> put_flash(:info, dgettext("admin", "Upstream deleted")) |> load_upstreams()}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Failed to delete upstream"))}
    end
  end

  def handle_event("toggle", %{"id" => id}, socket) do
    upstream = Upstreams.get!(id)
    enabled = !upstream.enabled

    case Upstreams.update(upstream, %{enabled: enabled}) do
      {:ok, updated} ->
        Backplane.Admin.Audit.record("upstream.toggle", "upstream", upstream.id)

        if enabled do
          stop_runtime(updated)
          start_runtime(updated)
        else
          stop_runtime(updated)
        end

        message =
          if enabled,
            do: dgettext("admin", "Upstream enabled"),
            else: dgettext("admin", "Upstream disabled")

        {:noreply, socket |> put_flash(:info, message) |> load_upstreams()}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Failed to update upstream"))}
    end
  end

  def handle_event("connect", %{"id" => id}, socket) do
    upstream = Upstreams.get!(id)

    if upstream.enabled do
      stop_runtime(upstream)

      case start_runtime(upstream) do
        {:ok, _pid} ->
          Backplane.Admin.Audit.record("upstream.connect_start", "upstream", upstream.id)

          {:noreply,
           socket
           |> put_flash(:info, dgettext("admin", "Connection attempt started"))
           |> load_upstreams()}

        {:error, reason} ->
          {:noreply,
           socket
           |> put_flash(
             :error,
             dgettext("errors", "Failed to start connection: %{reason}", reason: inspect(reason))
           )
           |> load_upstreams()}
      end
    else
      {:noreply,
       put_flash(socket, :error, dgettext("errors", "Enable upstream before connecting"))}
    end
  end

  # ── Private helpers ─────────────────────────────────────────────────────────

  defp load_upstreams(socket) do
    upstreams = safe_call(fn -> Upstreams.list() end, [])
    runtime = safe_call(fn -> Pool.list_upstreams() end, [])
    runtime_map = Map.new(runtime, fn u -> {u.name, u} end)

    assign(socket,
      loading: false,
      upstreams: upstreams,
      host_services: HostServices.options(:mcp),
      runtime_status: runtime_map
    )
  end

  defp load_credentials(socket) do
    creds = safe_call(fn -> Credentials.list() end, [])
    known_names = MapSet.new(creds, & &1.name)

    base_options =
      [
        {"", dgettext("admin", "Select a credential...")}
        | Enum.map(creds, fn c -> {c.name, "#{c.name} (#{c.kind})"} end)
      ]

    # Preserve current selection if it references a credential that no longer exists in the store
    options =
      case socket.assigns[:editing] do
        %McpUpstream{credential: current} when is_binary(current) and current != "" ->
          if MapSet.member?(known_names, current) do
            base_options
          else
            base_options ++ [{current, dgettext("admin", "%{name} (missing)", name: current)}]
          end

        _ ->
          base_options
      end

    assign(socket, credential_options: options)
  end

  defp safe_call(fun, default) do
    fun.()
  rescue
    _ -> default
  end

  defp upstream_form(%Ecto.Changeset{} = changeset) do
    changeset
    |> changeset_params()
    |> to_form(
      as: :mcp_upstream,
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

  defp start_runtime(upstream) do
    upstream
    |> Upstreams.runtime_config()
    |> Pool.start_upstream()
  end

  defp stop_runtime(upstream) do
    upstream.name
    |> runtime_pids_for_name()
    |> Enum.each(&Pool.stop_upstream/1)

    :ok
  end

  defp runtime_pids_for_name(name) do
    Pool.list_upstream_pids()
    |> Enum.filter(fn {_pid, status} -> status.name == name end)
    |> Enum.map(fn {pid, _status} -> pid end)
  end

  defp prepare_params(params) do
    params
    |> Map.put("args", parse_args(params["args"]))
    |> Map.put("headers", parse_headers(params["headers"]))
    |> then(fn p ->
      case p["timeout_ms"] do
        "" -> Map.put(p, "timeout_ms", nil)
        _ -> p
      end
    end)
    |> then(fn p ->
      case p["refresh_interval_ms"] do
        "" -> Map.put(p, "refresh_interval_ms", nil)
        _ -> p
      end
    end)
    |> then(fn p ->
      case p["credential"] do
        "" -> Map.put(p, "credential", nil)
        _ -> p
      end
    end)
    |> then(fn p ->
      case p["auth_header_name"] do
        "" -> Map.put(p, "auth_header_name", nil)
        _ -> p
      end
    end)
  end

  defp parse_args(nil), do: []
  defp parse_args(""), do: []

  defp parse_args(val) when is_binary(val) do
    val
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_args(val) when is_list(val), do: val

  defp parse_headers(nil), do: %{}
  defp parse_headers(""), do: %{}

  defp parse_headers(val) when is_binary(val) do
    case Formata.JSON.decode(val) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp parse_headers(val) when is_map(val), do: val

  defp service_label(options, id) do
    case List.keyfind(options, id, 0) do
      {_, name} -> name
      nil -> dgettext("admin", "Unavailable Host Agent service")
    end
  end

  defp host_options(options, current) do
    options =
      if current in [nil, ""] or List.keymember?(options, current, 0),
        do: options,
        else: [{current, service_label(options, current)} | options]

    [{"", dgettext("admin", "Direct HTTP")} | options]
  end

  defp transport_value(form) do
    Phoenix.HTML.Form.input_value(form, :transport) || "http"
  end

  defp auth_scheme_value(form) do
    Phoenix.HTML.Form.input_value(form, :auth_scheme) || "none"
  end

  defp protocol_version_value(form) do
    Phoenix.HTML.Form.input_value(form, :protocol_version) || "2025-11-25"
  end

  defp safe_negotiated_version(%{negotiated_version: version}) when is_binary(version) do
    case ProtocolRegistry.profile(version) do
      {:ok, _profile} -> version
      :error -> nil
    end
  end

  defp safe_negotiated_version(_status), do: nil

  defp args_display(args) when is_list(args), do: Enum.join(args, ", ")
  defp args_display(_), do: ""

  defp headers_display(headers) when is_map(headers) and map_size(headers) > 0 do
    Formata.JSON.encode!(headers, pretty: true)
  rescue
    _error in [ArgumentError, Protocol.UndefinedError, ErlangError] -> "{}"
  end

  defp headers_display(_), do: ""

  defp runtime_badge_color(%{status: :connected}), do: "success"
  defp runtime_badge_color(%{status: :degraded}), do: "warning"
  defp runtime_badge_color(_), do: "error"

  defp status_label(:connected), do: dgettext("admin", "Connected")
  defp status_label(:degraded), do: dgettext("admin", "Degraded")
  defp status_label(:disconnected), do: dgettext("admin", "Disconnected")
  defp status_label(:modern), do: dgettext("admin", "Modern")
  defp status_label(:legacy), do: dgettext("admin", "Legacy")
  defp status_label(value), do: value |> to_string() |> String.capitalize()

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
      <%= case @live_action do %>
        <% :index -> %>
          {list_view(assigns)}
        <% action when action in [:new, :edit] -> %>
          {form_view(assigns)}
      <% end %>
    </div>
    """
  end

  defp list_view(assigns) do
    ~H"""
    <div>
      <div class="flex items-center justify-between mb-6">
        <div class="flex items-center gap-3">
          <h1 class="text-2xl font-bold">{dgettext("admin", "Upstream MCP Servers")}</h1>
        </div>
        <.dm_btn :if={@upstreams == []} patch={~p"/mcp/upstreams/new"} variant="primary" size="sm">{dgettext("admin", "New Upstream")}</.dm_btn>
      </div>

      <div :if={@upstreams == []} class="text-on-surface-variant">
        {dgettext("admin", "No upstream MCP servers configured. Click \"New Upstream\" to add one.")}
      </div>

      <.enhance_data_grid id="upstream-mcp-grid" :if={@upstreams != []} class="overflow-x-auto">
        <:toolbar>
          <.dm_tooltip :let={attrs} content={dgettext("admin", "New Upstream")} position="bottom">
            <.dm_btn {attrs} patch={~p"/mcp/upstreams/new"} variant="primary" shape="square" size="xs"
              aria-label={dgettext("admin", "New Upstream")}>
              <.dm_icon name="ui:add" class="size-4" />
            </.dm_btn>
          </.dm_tooltip>
        </:toolbar>
        <table class="min-w-full text-sm">
          <thead class="bg-surface-container-high text-on-surface">
            <tr>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Name")}</th>
              <th data-filter-options={JSON.encode!(enum_options(:enabled))} scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Enabled")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Prefix")}</th>
              <th data-filter-options={JSON.encode!(enum_options(~w(http stdio)))} scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Transport")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "URL or Host Agent service")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Command")}</th>
              <th data-filter-options={JSON.encode!(enum_options([{"none", "—"} | Enum.map(~w(connected connecting degraded disconnected)a, &{&1, status_label(&1)})]))} scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Status")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Tools")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Actions")}</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-outline-variant">
            <tr :for={upstream <- @upstreams} class="hover:bg-surface-container-high">
              <td class="px-3 py-1.5 align-middle">
                <span class="font-medium">{upstream.name}</span>
              </td>
              <td class="px-3 py-1.5 align-middle" data-grid-value={to_string(upstream.enabled)}>
                <.dm_badge variant={if upstream.enabled, do: "success", else: "ghost"} size="sm">
                  {if upstream.enabled, do: dgettext("common", "Enabled"), else: dgettext("common", "Disabled")}
                </.dm_badge>
              </td>
              <td class="px-3 py-1.5 align-middle">
                <span class="text-xs text-on-surface-variant font-mono">{upstream.prefix}::</span>
              </td>
              <td class="px-3 py-1.5 align-middle">
                <.dm_badge variant="info" soft size="sm">{upstream.transport}</.dm_badge>
              </td>
              <td class="px-3 py-1.5 align-middle">
                <code class="break-all">{if upstream.host_service_id, do: service_label(@host_services, upstream.host_service_id), else: upstream.url || "—"}</code>
              </td>
              <td class="px-3 py-1.5 align-middle">
                <code class="break-all">{upstream.command || "—"}</code>
              </td>
              <td class="px-3 py-1.5 align-middle">
                <.dm_popover
                  :if={rs = @runtime_status[upstream.name]}
                  id={"upstream-status-#{upstream.id}"}
                  placement="bottom-start"
                  class="min-w-56"
                >
                  <:trigger :let={trigger_attrs}>
                    <%!-- show-popover (not toggle) so a click after hover keeps it open; interestfor adds hover/focus --%>
                    <button
                      type="button"
                      id={"upstream-status-trigger-#{upstream.id}"}
                      class="cursor-pointer rounded-full focus-visible:outline-2 focus-visible:outline-primary"
                      aria-label={
                        dgettext("admin", "%{name} status: %{status}. Show protocol details",
                          name: upstream.name,
                          status: status_label(rs.status)
                        )
                      }
                      {Map.merge(trigger_attrs, %{
                        "command" => "show-popover",
                        "interestfor" => "upstream-status-#{upstream.id}"
                      })}
                    >
                      <.dm_badge soft size="sm" data-grid-value={rs.status} variant={runtime_badge_color(rs)}>{status_label(rs.status)}</.dm_badge>
                    </button>
                  </:trigger>
                  <dl class="grid grid-cols-[max-content_minmax(0,1fr)] gap-x-4 gap-y-1 text-xs">
                    <dt class="text-on-surface-variant">{dgettext("common", "Status")}</dt>
                    <dd>{status_label(rs.status)}</dd>
                    <%= if preference = Map.get(rs, :protocol_preference) do %>
                      <dt class="text-on-surface-variant">{dgettext("admin", "Preference")}</dt>
                      <dd class="font-mono">{preference}</dd>
                    <% end %>
                    <%= if version = safe_negotiated_version(rs) do %>
                      <dt class="text-on-surface-variant">{dgettext("admin", "Negotiated")}</dt>
                      <dd class="font-mono">{version}</dd>
                    <% end %>
                    <%= if era = Map.get(rs, :era) do %>
                      <dt class="text-on-surface-variant">{dgettext("admin", "Era")}</dt>
                      <dd>{status_label(era)}</dd>
                    <% end %>
                    <%= if status = Map.get(rs, :negotiation_status) do %>
                      <dt class="text-on-surface-variant">{dgettext("admin", "Negotiation")}</dt>
                      <dd>{status_label(status)}</dd>
                    <% end %>
                  </dl>
                </.dm_popover>
                <span data-grid-value="none" :if={!@runtime_status[upstream.name]} class="text-on-surface-variant">&mdash;</span>
              </td>
              <td class="px-3 py-1.5 align-middle">
                <.dm_badge :if={rs = @runtime_status[upstream.name]} variant="ghost">
                  {rs.tool_count || 0}
                </.dm_badge>
                <span :if={!@runtime_status[upstream.name]} class="text-on-surface-variant">&mdash;</span>
              </td>
              <td class="px-3 py-1.5 align-middle">
                <div class="flex items-center gap-1">
                  <.dm_tooltip :let={tooltip_attrs} content={dgettext("common", "Edit")} position="bottom">
                    <.dm_btn {tooltip_attrs}
                      patch={~p"/mcp/upstreams/#{upstream.id}/edit"}
                      size="xs"
                      shape="circle"
                      variant="outline"
                      aria-label={dgettext("admin", "Edit %{name} upstream", name: upstream.name)}
                    >
                      <.dm_icon name="ui:edit" class="w-4 h-4" />
                    </.dm_btn>
                  </.dm_tooltip>
                  <.dm_tooltip :let={tooltip_attrs} content={
                      if upstream.enabled,
                        do: dgettext("common", "Disable"),
                        else: dgettext("common", "Enable")
                    } position="bottom">
                    <.dm_btn {tooltip_attrs}
                      size="xs"
                      shape="circle"
                      variant={if upstream.enabled, do: "warning", else: "primary"}
                      aria-label={
                        if upstream.enabled,
                          do: dgettext("admin", "Disable %{name} upstream", name: upstream.name),
                          else: dgettext("admin", "Enable %{name} upstream", name: upstream.name)
                      }
                      phx-click="toggle"
                      phx-value-id={upstream.id}
                    >
                      <.dm_icon
                        name={if upstream.enabled, do: "ui:disable", else: "ui:enable"}
                        class="w-4 h-4"
                      />
                    </.dm_btn>
                  </.dm_tooltip>
                  <.dm_tooltip :let={tooltip_attrs} content={dgettext("admin", "Connect")} position="bottom">
                    <.dm_btn {tooltip_attrs}
                      size="xs"
                      shape="circle"
                      variant="primary"
                      aria-label={dgettext("admin", "Connect %{name} upstream", name: upstream.name)}
                      phx-click="connect"
                      phx-value-id={upstream.id}
                    >
                      <.dm_icon name="ui:connection" class="w-4 h-4" />
                    </.dm_btn>
                  </.dm_tooltip>
                  <.dm_tooltip :let={tooltip_attrs} content={dgettext("common", "Delete")} position="bottom">
                    <.dm_btn {tooltip_attrs}
                      size="xs"
                      shape="circle"
                      variant="error"
                      aria-label={dgettext("admin", "Delete %{name} upstream", name: upstream.name)}
                      phx-click="delete"
                      phx-value-id={upstream.id}
                      data-confirm={dgettext("admin", "Delete upstream %{name}?", name: upstream.name)}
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
    </div>
    """
  end

  defp form_view(assigns) do
    ~H"""
    <div>
      <div class="flex items-center gap-3 mb-6">
        <.link patch={~p"/mcp/upstreams"} class="inline-flex items-center gap-2 text-sm text-primary hover:underline">
          <.dm_icon name="ui:arrow-left" class="size-4 shrink-0" />
          {dgettext("admin", "Upstreams")}
        </.link>
        <h1 class="text-2xl font-bold">
          {if @editing == :new,
            do: dgettext("admin", "New Upstream"),
            else: dgettext("admin", "Edit %{name}", name: @editing.name)}
        </h1>
      </div>

      <.dm_card variant="bordered">
        <.form
          for={@form}
          id="upstream-form"
          phx-change="validate"
          phx-submit="save"
          class="space-y-4"
        >
          <div class="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <div>
              <.dm_input
                id="upstream-name"
                name="mcp_upstream[name]"
                label={dgettext("common", "Name")}
                value={@form[:name].value}
                placeholder="my-upstream"
              />
              <.form_error field={@form[:name]} />
            </div>
            <div>
              <.dm_input
                id="upstream-prefix"
                name="mcp_upstream[prefix]"
                label={dgettext("admin", "Prefix")}
                value={@form[:prefix].value}
                placeholder="myup"
              />
              <.form_error field={@form[:prefix]} />
            </div>
          </div>

          <div class="grid grid-cols-1 gap-4 sm:grid-cols-3">
            <div>
              <.dm_select
                id="upstream-transport"
                name="mcp_upstream[transport]"
                label={dgettext("admin", "Transport")}
                options={[{"http", dgettext("admin", "HTTP")}, {"stdio", dgettext("admin", "Stdio")}]}
                value={transport_value(@form)}
              />
              <.form_error field={@form[:transport]} />
            </div>
            <div>
              <.dm_select
                id="upstream-auth-scheme"
                name="mcp_upstream[auth_scheme]"
                label={dgettext("admin", "Auth Scheme")}
                options={[
                  {"none", dgettext("common", "None")},
                  {"bearer", dgettext("admin", "Bearer Token")},
                  {"x_api_key", dgettext("admin", "X-API-Key")},
                  {"custom_header", dgettext("admin", "Custom Header")}
                ]}
                value={auth_scheme_value(@form)}
              />
              <.form_error field={@form[:auth_scheme]} />
            </div>
            <div>
              <.dm_select
                id="upstream-credential"
                name="mcp_upstream[credential]"
                label={dgettext("admin", "Credential")}
                options={@credential_options}
                value={@form[:credential].value || ""}
              />
              <p class="text-xs text-on-surface-variant mt-1">
                {dgettext("admin", "Select from the")} <.link
                  navigate={~p"/system/credentials"}
                  class="text-primary underline"
                >{dgettext("admin", "credential store")}</.link>.
              </p>
              <.form_error field={@form[:credential]} />
            </div>
          </div>

          <div :if={transport_value(@form) == "http"} class="space-y-4">
            <.dm_select
              id="upstream-host-service"
              name="mcp_upstream[host_service_id]"
              label={dgettext("admin", "Host Agent MCP service")}
              options={host_options(@host_services, @form[:host_service_id].value)}
              value={@form[:host_service_id].value || ""}
            />
            <.form_error field={@form[:host_service_id]} />
            <p :if={@form[:host_service_id].value not in [nil, ""]} class="text-sm text-on-surface-variant">
              {dgettext("admin", "After saving, select Connect to discover tools through the Host Agent.")}
            </p>
            <div :if={@form[:host_service_id].value in [nil, ""]} class="space-y-4">
              <.dm_input
                id="upstream-url"
                name="mcp_upstream[url]"
                label={dgettext("admin", "URL")}
                value={@form[:url].value || ""}
                placeholder="https://example.com/mcp"
              />
              <.form_error field={@form[:url]} />
              <.outbound_proxy_select field={@form[:outbound_proxy_id]} />
            </div>
          </div>

          <div>
            <.dm_select
              id="upstream-protocol-version"
              name="mcp_upstream[protocol_version]"
              label={dgettext("admin", "Protocol preference")}
              options={[
                {"2025-11-25", dgettext("admin", "2025-11-25 (legacy default)")},
                {"2026-07-28", dgettext("admin", "2026-07-28 (strict modern)")},
                {"auto", dgettext("admin", "Auto (modern discovery, classified legacy fallback)")}
              ]}
              value={protocol_version_value(@form)}
            />
            <.form_error field={@form[:protocol_version]} />
          </div>

          <div :if={transport_value(@form) == "stdio"} class="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <div>
              <.dm_input
                id="upstream-command"
                name="mcp_upstream[command]"
                label={dgettext("admin", "Command")}
                value={@form[:command].value || ""}
                placeholder="/usr/bin/node"
              />
              <.form_error field={@form[:command]} />
            </div>
            <div>
              <.dm_input
                id="upstream-args"
                name="mcp_upstream[args]"
                label={dgettext("admin", "Args (comma-separated)")}
                value={args_display(@form[:args].value)}
                placeholder="server.js,--port,3000"
              />
              <.form_error field={@form[:args]} />
            </div>
          </div>

          <div :if={auth_scheme_value(@form) == "custom_header"}>
            <.dm_input
              id="upstream-auth-header-name"
              name="mcp_upstream[auth_header_name]"
              label={dgettext("admin", "Auth Header Name")}
              value={@form[:auth_header_name].value || ""}
              placeholder="X-Custom-Key"
            />
            <.form_error field={@form[:auth_header_name]} />
          </div>

          <div class="grid grid-cols-1 gap-4 sm:grid-cols-2">
            <div>
              <.dm_input
                id="upstream-timeout-ms"
                name="mcp_upstream[timeout_ms]"
                label={dgettext("admin", "Timeout (ms)")}
                type="number"
                value={@form[:timeout_ms].value}
              />
              <.form_error field={@form[:timeout_ms]} />
            </div>
            <div>
              <.dm_input
                id="upstream-refresh-interval-ms"
                name="mcp_upstream[refresh_interval_ms]"
                label={dgettext("admin", "Refresh Interval (ms)")}
                type="number"
                value={@form[:refresh_interval_ms].value}
              />
              <.form_error field={@form[:refresh_interval_ms]} />
            </div>
          </div>

          <div>
            <.dm_textarea
              id="upstream-headers"
              name="mcp_upstream[headers]"
              label={dgettext("admin", "Headers (JSON object, optional)")}
              rows={3}
              value={headers_display(@form[:headers].value)}
              placeholder={~s({"X-Custom": "value"})}
              class="font-mono"
            />
            <.form_error field={@form[:headers]} />
          </div>

          <div class="flex gap-2 pt-2">
            <.dm_btn type="submit" variant="primary">{dgettext("common", "Save")}</.dm_btn>
            <.dm_btn patch={~p"/mcp/upstreams"}>{dgettext("common", "Cancel")}</.dm_btn>
          </div>
        </.form>
      </.dm_card>
    </div>
    """
  end
end
