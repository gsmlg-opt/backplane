defmodule Backplane.Admin.ManagedLive do
  use Backplane.Admin, :live_view

  alias Backplane.Math.Config, as: MathConfig
  alias Backplane.Settings
  alias Backplane.Registry.ToolRegistry

  @toggle_lock {__MODULE__, :service_toggle}

  @managed_services [
    %{module: Backplane.Services.Image, name: "Image", setting_key: "services.image.enabled"},
    %{
      module: Backplane.Services.Day,
      name: "Day",
      setting_key: "services.day.enabled"
    },
    %{
      module: Backplane.Services.Web,
      name: "Web"
    },
    %{
      module: Backplane.Memory.Tools,
      name: "Memory",
      setting_key: "services.memory.enabled"
    },
    %{
      module: Backplane.Services.Math,
      name: "Math"
    }
  ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, current_path: "/mcp/managed", loading: true)}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    {:noreply, load_services(socket)}
  end

  @impl true
  def handle_event("refresh_grid", _params, socket),
    do: {:noreply, load_services(socket)}

  def handle_event("toggle", %{"prefix" => prefix}, socket) do
    result =
      case Enum.find(@managed_services, &(&1.module.prefix() == prefix)) do
        nil ->
          {:error, :unknown_service}

        service ->
          toggle_enabled(service.module)
      end

    socket =
      case result do
        :ok ->
          Backplane.Admin.Audit.record("managed_service.toggle", "managed_service", prefix)
          put_flash(socket, :info, dgettext("admin", "Service updated"))

        {:ok, _result} ->
          Backplane.Admin.Audit.record("managed_service.toggle", "managed_service", prefix)
          put_flash(socket, :info, dgettext("admin", "Service updated"))

        {:error, _reason} ->
          put_flash(socket, :error, dgettext("errors", "Failed to update service"))

        _unexpected ->
          put_flash(socket, :error, dgettext("errors", "Failed to update service"))
      end

    {:noreply, load_services(socket)}
  end

  defp load_services(socket) do
    tools = safe_call(fn -> ToolRegistry.list_all() end, [])

    services =
      Enum.map(@managed_services, fn svc ->
        mod = svc.module
        prefix = mod.prefix()
        enabled = mod.enabled?()
        tool_count = Enum.count(tools, fn t -> t.origin == {:managed, prefix} end)

        Map.merge(svc, %{
          prefix: prefix,
          description: service_description(mod),
          enabled: enabled,
          tool_count: tool_count,
          tools: Enum.filter(tools, fn t -> t.origin == {:managed, prefix} end),
          settings_path: "/mcp/managed/#{prefix}"
        })
      end)

    assign(socket, loading: false, services: services)
  end

  defp service_description(Backplane.Services.Image),
    do: dgettext("admin", "Generate and edit persistent image assets")

  defp service_description(Backplane.Services.Day), do: dgettext("admin", "Date/time utilities")

  defp service_description(Backplane.Services.Web),
    do: dgettext("admin", "Fetch HTTP(S) pages, search the web, and search X")

  defp service_description(Backplane.Memory.Tools),
    do: dgettext("admin", "Search, read, remember, and forget global memory records")

  defp service_description(Backplane.Services.Math),
    do: dgettext("admin", "Evaluate math expressions with the native math engine")

  defp safe_call(fun, default) do
    fun.()
  rescue
    _ -> default
  end

  defp set_enabled(Backplane.Services.Image = mod, enabled) do
    with :ok <- Settings.set("services.image.enabled", enabled), do: sync_registry(mod, enabled)
  end

  defp set_enabled(Backplane.Services.Day = mod, enabled) do
    with :ok <- Settings.set("services.day.enabled", enabled), do: sync_registry(mod, enabled)
  end

  defp set_enabled(Backplane.Services.Web = mod, enabled) do
    with :ok <- Settings.set("services.web.enabled", enabled), do: sync_registry(mod, enabled)
  end

  defp set_enabled(Backplane.Memory.Tools = mod, enabled) do
    with :ok <- Settings.set("services.memory.enabled", enabled), do: sync_registry(mod, enabled)
  end

  defp set_enabled(Backplane.Services.Math, enabled), do: MathConfig.save(%{enabled: enabled})

  defp toggle_enabled(mod) do
    prefix = mod.prefix()

    case :global.trans(
           {{@toggle_lock, prefix}, self()},
           fn -> set_enabled(mod, !mod.enabled?()) end,
           [node()]
         ) do
      :aborted -> {:error, :toggle_lock_aborted}
      result -> result
    end
  catch
    :exit, reason -> {:error, {:toggle_lock_failed, reason}}
  end

  defp sync_registry(mod, true) do
    ToolRegistry.deregister_managed(mod.prefix())
    ToolRegistry.register_managed(mod.prefix(), mod.tools())
  end

  defp sync_registry(mod, false) do
    ToolRegistry.deregister_managed(mod.prefix())
  end

  defp tool_short_name(tool_name) do
    case String.split(tool_name, "::", parts: 2) do
      [_prefix, short] -> short
      _ -> tool_name
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <div class="flex items-center gap-3 mb-6">
        <h1 class="text-2xl font-bold">{dgettext("admin", "Managed Services")}</h1>
      </div>

      <.enhance_data_grid id="managed-services-grid" class="overflow-x-auto"
        columns={[%{id: "name"}, %{id: "prefix"}, %{id: "description"}, %{id: "status"}, %{id: "tool_count", value_type: "number"}, %{id: "tools"}, %{id: "actions"}]}>
        <table class="min-w-full text-sm">
          <thead class="bg-surface-container-high text-on-surface">
            <tr>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Service")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Prefix")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Description")}</th>
              <th data-filter-options={JSON.encode!(enum_options(:enabled))} scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Status")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Tool count")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("admin", "Tools")}</th>
              <th scope="col" class="px-3 py-2 text-left font-semibold">{dgettext("common", "Actions")}</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-outline-variant">
            <tr :for={service <- @services} class="hover:bg-surface-container-high">
              <td class="px-3 py-1.5 align-middle font-medium">{service.name}</td>
              <td class="px-3 py-1.5 align-middle">
                <span class="font-mono text-on-surface-variant">{service.prefix}::</span>
              </td>
              <td class="px-3 py-1.5 align-middle text-on-surface-variant">{service.description}</td>
              <td class="px-3 py-1.5 align-middle">
                <.dm_badge data-grid-value={to_string(service.enabled)} variant={if service.enabled, do: "success", else: "ghost"}>
                  {if service.enabled, do: dgettext("common", "Enabled"), else: dgettext("common", "Disabled")}
                </.dm_badge>
              </td>
              <td class="px-3 py-1.5 align-middle" data-grid-value={service.tool_count}>
                {service.tool_count}
              </td>
              <td class="px-3 py-1.5 align-middle">
                <span :if={!service.enabled or service.tools == []} class="text-on-surface-variant">—</span>
                <div :if={service.enabled and service.tools != []} class="flex flex-wrap gap-1">
                  <.link
                    :for={tool <- service.tools}
                    navigate={"/mcp/managed/#{service.prefix}/tool/#{tool_short_name(tool.name)}"}
                  >
                    <.dm_badge variant="ghost" class="cursor-pointer hover:bg-surface-container-high transition-colors">
                      {tool.name}
                    </.dm_badge>
                  </.link>
                </div>
              </td>
              <td class="px-3 py-1.5 align-middle">
                <div class="flex items-center gap-1">
                  <.dm_tooltip :let={tooltip_attrs} content={dgettext("admin", "Settings")} position="bottom">
                    <.dm_btn {tooltip_attrs}
                      navigate={service.settings_path}
                      size="xs"
                      shape="circle"
                      variant="outline"
                      aria-label={dgettext("admin", "Open %{name} settings", name: service.name)}
                    >
                      <.dm_icon name="ui:settings" class="w-4 h-4" />
                    </.dm_btn>
                  </.dm_tooltip>
                  <.dm_tooltip :let={tooltip_attrs} content={if service.enabled, do: dgettext("common", "Disable"), else: dgettext("common", "Enable")} position="bottom">
                    <.dm_btn {tooltip_attrs}
                      size="xs"
                      shape="circle"
                      variant={if service.enabled, do: "warning", else: "primary"}
                      aria-label={if service.enabled, do: dgettext("admin", "Disable %{name} service", name: service.name), else: dgettext("admin", "Enable %{name} service", name: service.name)}
                      phx-click="toggle"
                      phx-value-prefix={service.prefix}
                    >
                      <.dm_icon
                        name={if service.enabled, do: "ui:disable", else: "ui:enable"}
                        class="w-4 h-4"
                      />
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
end
