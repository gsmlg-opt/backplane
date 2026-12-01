defmodule Backplane.Admin.PluginsLive do
  @moduledoc "Plugin candidates, immutable releases, sources and consumer distribution."
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.OutboundProxySelect
  import Backplane.Admin.Components.Pagination
  alias Backplane.Admin.PluginTablePage
  alias Backplane.Plugins
  alias Backplane.Plugins.Source
  alias Backplane.Plugins.Marketplaces
  alias Backplane.Plugins.Craft
  alias Backplane.Plugins.Presets
  alias Backplane.Settings.Credentials

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       current_path: "/plugins",
       plugins: [],
       releases: [],
       release_details: %{},
       channels: [],
       sources: [],
       installations: [],
       selected: nil,
       modal: nil,
       form_error: nil,
       marketplace: nil,
       catalog_selection: MapSet.new(),
       catalog_filters: %{"q" => ""},
       list_page: PluginTablePage.page([]),
       report_pages: %{},
       support_page: %{},
       source_form: to_form(%{}, as: :source),
       editing_source: nil,
       builtin_sources: Presets.list(),
       credentials: [],
       busy: []
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    path =
      case socket.assigns.live_action do
        :upstreams -> "/plugins/upstreams"
        :craft -> "/plugins/craft"
        :marketplace -> "/plugins/marketplace"
        _ -> "/plugins"
      end

    selected = Plugins.get_plugin(params["id"])

    if socket.assigns.live_action == :show and is_nil(selected),
      do: raise(Ecto.NoResultsError, queryable: Backplane.Plugins.Plugin)

    {:noreply,
     socket
     |> reset_modal()
     |> assign(
       current_path: path,
       selected: selected,
       catalog_selection: MapSet.new(),
       catalog_filters: %{"q" => ""},
       list_page: PluginTablePage.page([]),
       report_pages: %{},
       support_page: %{}
     )
     |> reload()}
  end

  @impl true
  def handle_event("table-page", params, socket) do
    request = PluginTablePage.request(socket.assigns.list_page, params)
    {:noreply, paginate(socket, request)}
  end

  def handle_event("catalog-filter", params, %{assigns: %{live_action: :index}} = socket) do
    filters =
      params
      |> Map.take(~w(q source status))
      |> Map.filter(fn {_field, value} -> is_binary(value) and value != "" end)
      |> Map.put_new("q", "")

    {:noreply,
     socket
     |> assign(catalog_filters: filters)
     |> paginate(%{socket.assigns.list_page | page: 1})}
  end

  def handle_event("report-page-" <> id, params, socket) do
    if Enum.any?(socket.assigns.list_page.rows, &(&1.id == id)) do
      report_pages = socket.assigns.report_pages
      request = PluginTablePage.request(Map.get(report_pages, id, %{}), params)
      {:noreply, assign(socket, :report_pages, Map.put(report_pages, id, request))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("support-page", params, socket) do
    request = PluginTablePage.request(socket.assigns.support_page, params)
    {:noreply, assign(socket, :support_page, request)}
  end

  def handle_event(
        "catalog-selection",
        %{"id" => id} = params,
        %{assigns: %{live_action: :index}} = socket
      ) do
    ids = socket.assigns.catalog_selection
    page_ids = MapSet.new(socket.assigns.list_page.rows, & &1.id)

    selection =
      cond do
        id == "page" and params["visible"] != catalog_page_key(socket.assigns.list_page.rows) ->
          ids

        id == "page" and MapSet.subset?(page_ids, ids) ->
          MapSet.difference(ids, page_ids)

        id == "page" ->
          MapSet.union(ids, page_ids)

        not MapSet.member?(page_ids, id) ->
          ids

        MapSet.member?(ids, id) ->
          MapSet.delete(ids, id)

        true ->
          MapSet.put(ids, id)
      end

    {:noreply, assign(socket, catalog_selection: selection)}
  end

  def handle_event(
        "catalog-enable",
        %{"enabled" => value},
        %{assigns: %{live_action: :index}} = socket
      )
      when value in ["true", "false"] do
    ids = MapSet.to_list(socket.assigns.catalog_selection)

    case Plugins.set_enabled(ids, value == "true") do
      {:ok, count} ->
        {:noreply,
         socket
         |> assign(catalog_selection: MapSet.new())
         |> reload()
         |> put_flash(:info, dgettext("admin", "%{count} plugins updated", count: count))}

      {:error, :source_disabled} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("errors", "Enable the upstream before enabling its plugins.")
         )}

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("errors", "The selected plugins could not be updated.")
         )}
    end
  end

  def handle_event("add-source", _, socket) do
    {:noreply,
     socket
     |> reset_modal()
     |> assign(modal: :source, source_form: to_form(%{"kind" => "marketplace"}, as: :source))}
  end

  def handle_event("change-source", %{"source" => params}, socket),
    do: {:noreply, assign(socket, source_form: to_form(params, as: :source))}

  def handle_event("sync-preset", %{"id" => id}, socket) do
    with preset when not is_nil(preset) <-
           Enum.find(socket.assigns.builtin_sources, &(&1.id == id)),
         {:ok, source} <- Presets.open_source(preset) do
      start_sync(reload(socket), source.id)
    else
      _ ->
        {:noreply,
         put_flash(socket, :error, dgettext("errors", "Marketplace could not be added"))}
    end
  end

  def handle_event("cancel", _, socket),
    do: {:noreply, reset_modal(socket)}

  def handle_event("inspect-package", %{"id" => id}, %{assigns: %{live_action: :show}} = socket) do
    if Enum.any?(socket.assigns.releases, &(&1.id == id)) do
      details =
        Map.put_new_lazy(socket.assigns.release_details, id, fn ->
          component_details(Plugins.get_release(id))
        end)

      {:noreply, assign(socket, release_details: details)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("publish", %{"release" => %{"id" => id, "channel" => channel}}, socket) do
    result =
      if socket.assigns.live_action == :show and is_binary(channel) and String.trim(channel) != "" and
           Enum.any?(socket.assigns.releases, &(&1.id == id)),
         do: Plugins.publish_release(id, String.trim(channel)),
         else: {:error, :invalid_selection}

    finish(socket, result, dgettext("admin", "Global channel updated"))
  end

  def handle_event("edit-source", %{"id" => id}, socket) do
    case Plugins.get_source(id) do
      nil ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Source not found"))}

      source ->
        fields =
          ~w(name url ref path kind credential_name outbound_proxy_id auto_publish interval_seconds priority)a

        params = Map.new(fields, fn field -> {to_string(field), Map.get(source, field)} end)

        {:noreply,
         assign(socket,
           modal: :source,
           form_error: nil,
           editing_source: source,
           source_form: to_form(params, as: :source)
         )}
    end
  end

  def handle_event("save-source", %{"source" => attrs}, socket) do
    attrs =
      Map.take(
        attrs,
        ~w(name url ref path kind credential_name outbound_proxy_id auto_publish interval_seconds priority)
      )

    attrs =
      Map.update(attrs, "credential_name", nil, fn value ->
        if value == "", do: nil, else: value
      end)

    result =
      case socket.assigns.editing_source do
        %Source{} = source -> Plugins.update_source(source, attrs)
        nil -> Plugins.create_source(attrs)
      end

    case result do
      {:ok, source} when is_nil(socket.assigns.editing_source) and source.kind == "marketplace" ->
        start_sync(socket |> reset_modal() |> reload(), source.id)

      {:ok, _} ->
        {:noreply,
         socket
         |> reset_modal()
         |> put_flash(:info, dgettext("admin", "Plugin source saved"))
         |> reload()}

      {:error, :not_found} ->
        {:noreply,
         assign(socket,
           source_form: to_form(attrs, as: :source),
           form_error:
             dgettext(
               "errors",
               "This source was removed. Close this form and add it again if needed."
             )
         )}

      {:error, changeset} ->
        {:noreply, assign(socket, source_form: to_form(changeset, as: :source))}
    end
  end

  def handle_event("toggle-source", %{"id" => id}, socket) do
    case Plugins.get_source(id) do
      nil ->
        finish(socket, {:error, :not_found}, "")

      source ->
        finish(
          socket,
          Plugins.update_source(source, %{enabled: not source.enabled}),
          if(source.enabled,
            do: dgettext("admin", "Source and its plugins disabled"),
            else: dgettext("admin", "Source enabled. Enable its plugins in Catalog.")
          )
        )
    end
  end

  def handle_event("delete-source", %{"id" => id}, socket) do
    result =
      case Plugins.get_source(id) do
        nil -> {:error, :not_found}
        source -> Plugins.delete_source(source)
      end

    finish(
      socket,
      result,
      dgettext("admin", "Source and its plugins removed")
    )
  end

  def handle_event("sync-source", %{"id" => id}, socket), do: start_sync(socket, id)

  defp start_sync(socket, id) do
    if id in socket.assigns.busy do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> assign(busy: [id | socket.assigns.busy])
       |> start_async({:sync, id}, fn -> Plugins.sync_source(id) end)}
    end
  end

  @impl true
  def handle_async({:sync, id}, {:ok, {:ok, _}}, socket) do
    {:noreply,
     socket
     |> assign(busy: List.delete(socket.assigns.busy, id))
     |> put_flash(
       :info,
       dgettext("admin", "Source sync completed; inspect diagnostics for partial results")
     )
     |> reload()}
  end

  def handle_async({:sync, id}, _result, socket) do
    {:noreply,
     socket
     |> assign(busy: List.delete(socket.assigns.busy, id))
     |> put_flash(
       :error,
       dgettext("errors", "Source sync failed. Check the upstream status and diagnostics.")
     )
     |> reload()}
  end

  defp finish(socket, {:ok, _}, message),
    do: {:noreply, socket |> put_flash(:info, message) |> reload()}

  defp finish(socket, {:error, _}, _message),
    do:
      {:noreply,
       put_flash(
         socket,
         :error,
         dgettext("errors", "Operation failed; check the selected records and configuration")
       )}

  defp reset_modal(socket) do
    assign(socket,
      modal: nil,
      form_error: nil,
      editing_source: nil,
      source_form: to_form(%{}, as: :source)
    )
  end

  defp marketplace_urls(marketplace) do
    for {client, suffix, guidance} <- [
          {"Codex", "codex.git", "Add this Git URL as a plugin marketplace."},
          {"Cursor", "cursor.git",
           "Clone this Git repository for local installation, or publish it to a GitHub team marketplace."},
          {"Sigma", "sigma",
           "In Sigma Settings → Plugins, save this marketplace URL and select a plugin to install."},
          {"Synapsis", "synapsis",
           "In Synapsis Settings → Plugins, save this marketplace URL and select a plugin to install."}
        ] do
      %{
        client: client,
        url: Backplane.WebOrigins.api_url("/marketplaces/#{marketplace.slug}/#{suffix}"),
        guidance: guidance
      }
    end
  end

  defp reload(socket) do
    plugins = Plugins.list_plugins()
    sources = Plugins.list_sources()
    source_names = Map.new(sources, &{&1.id, &1.name})
    plugin_labels = Map.new(plugins, &{&1.id, plugin_label(&1, source_names)})
    selected = socket.assigns.selected

    releases = if selected, do: Plugins.list_release_summaries(selected.id), else: []

    marketplace = if socket.assigns.live_action == :marketplace, do: Marketplaces.backplane!()

    published =
      if marketplace do
        {:ok, entries} = Marketplaces.catalog(marketplace.slug)
        by_plugin = Map.new(plugins, &{&1.id, catalog_source(&1, source_names)})

        Enum.map(
          entries,
          &Map.put(&1, :source_name, Map.get(by_plugin, &1.plugin_id, &1.publisher))
        )
      else
        []
      end

    assign(socket,
      plugins: plugins,
      plugin_labels: plugin_labels,
      source_names: source_names,
      releases: releases,
      release_details: %{},
      channels:
        if(selected,
          do: Enum.filter(Plugins.list_channels(), &(&1.plugin_id == selected.id)),
          else: []
        ),
      sources: sources,
      installations:
        if(selected,
          do: Enum.filter(Plugins.list_installations(), &(&1.plugin_id == selected.id)),
          else: []
        ),
      marketplace: marketplace,
      published: published,
      credentials:
        if(socket.assigns.live_action == :upstreams,
          do: Enum.map(Credentials.list(), &{&1.name, &1.name}),
          else: []
        )
    )
    |> paginate(socket.assigns.list_page)
  end

  defp paginate(socket, request) do
    rows =
      case socket.assigns.live_action do
        :index -> catalog_rows(socket.assigns)
        :craft -> Enum.filter(socket.assigns.plugins, &Craft.local?/1)
        :upstreams -> socket.assigns.sources
        :show -> socket.assigns.releases
        _ -> []
      end

    assign(socket, list_page: PluginTablePage.page(rows, request))
  end

  defp catalog_rows(assigns) do
    %{"q" => q} = filters = assigns.catalog_filters
    keyword = catalog_text(String.trim(q))

    Enum.filter(assigns.plugins, fn plugin ->
      source = catalog_source(plugin, assigns.source_names)
      status = to_string(plugin.enabled)

      (filters["source"] == nil or catalog_text(filters["source"]) == catalog_text(source)) and
        (filters["status"] == nil or filters["status"] == status) and
        (keyword == "" or
           Enum.any?([plugin.name, source, catalog_status(plugin.enabled)], fn value ->
             String.contains?(catalog_text(value), keyword)
           end))
    end)
  end

  defp catalog_text(value),
    do: value |> String.normalize(:nfkc) |> String.downcase() |> String.normalize(:nfkc)

  defp catalog_source(plugin, names), do: Map.get(names, plugin.source_id, plugin.publisher)

  defp catalog_status(true), do: dgettext("common", "Enabled")
  defp catalog_status(false), do: dgettext("common", "Disabled")

  defp catalog_page_key(rows), do: Enum.map_join(rows, ",", & &1.id)

  defp catalog_hidden_count(assigns) do
    page_ids = MapSet.new(assigns.list_page.rows, & &1.id)
    assigns.catalog_selection |> MapSet.difference(page_ids) |> MapSet.size()
  end

  defp component_details(nil), do: %{status: dgettext("errors", "Release is unavailable")}

  defp component_details(release) do
    with {:ok, files} <- Backplane.PluginProtocol.Archive.unpack(release.artifact),
         {:ok, package} <- Backplane.PluginProtocol.load(files) do
      %{
        skills: Enum.map(package.skills, &Map.take(&1, [:name, :path])),
        mcp_servers: Map.keys(package.mcp_servers),
        files: Enum.sort(Map.keys(files)),
        client_extensions:
          if(is_map(release.manifest["extensions"]),
            do: Map.keys(release.manifest["extensions"]),
            else: []
          )
      }
    else
      _ -> %{status: dgettext("errors", "Artifact validation failed")}
    end
  end

  defp release_label(release),
    do:
      (release.upstream_version || dgettext("admin", "Unversioned")) <>
        " · " <> String.slice(release.artifact_digest, 0, 12)

  defp plugin_label(plugin, source_names) do
    if Craft.local?(plugin) do
      plugin.identity
    else
      Map.get(source_names, plugin.source_id, plugin.publisher) <> "/" <> plugin.name
    end
  end

  defp compatibility_rows do
    [
      %{
        client: dgettext("admin", "Shared Runtime"),
        portable: dgettext("admin", "Portable skills and MCP supported"),
        extensions: dgettext("admin", "Proprietary extensions are not implemented"),
        evidence:
          dgettext(
            "admin",
            "Shared host implementation; component availability depends on the consumer environment"
          )
      },
      %{
        client: "Codex",
        portable: dgettext("admin", "Native client interprets the package"),
        extensions:
          dgettext(
            "admin",
            "Interpreted by the native client; support for all extensions is not established"
          ),
        evidence: dgettext("admin", "Codex 0.163.0 sample skill and stdio MCP verified")
      },
      %{
        client: "Sigma",
        portable: dgettext("admin", "Marketplace plugins with skills and MCP servers"),
        extensions: dgettext("admin", "Proprietary extensions are not implemented"),
        evidence:
          dgettext(
            "admin",
            "Install the selected marketplace version in Sigma Settings → Plugins."
          )
      },
      %{
        client: "Synapsis",
        portable: dgettext("admin", "Marketplace plugins with skills and MCP servers"),
        extensions: dgettext("admin", "Proprietary extensions are not implemented"),
        evidence:
          dgettext(
            "admin",
            "Install the selected marketplace version in Synapsis Settings → Plugins."
          )
      }
    ]
  end

  defp catalog_header(assigns) do
    page_ids = MapSet.new(assigns.list_page.rows, & &1.id)

    state =
      cond do
        MapSet.disjoint?(page_ids, assigns.catalog_selection) -> "false"
        MapSet.subset?(page_ids, assigns.catalog_selection) -> "true"
        true -> "mixed"
      end

    assigns = assign(assigns, :selection_state, state)

    ~H"""
    <div class="flex items-center gap-2">
      <input type="checkbox" class="checkbox checkbox-sm shrink-0" id="catalog-select-all" aria-label={dgettext("admin", "Select all plugins on this page")} checked={@selection_state == "true"} phx-hook="SkillConfigSelection" aria-checked={@selection_state} phx-click="catalog-selection" phx-value-id="page" phx-value-visible={catalog_page_key(@list_page.rows)} disabled={@list_page.rows == []} />
      <span>{dgettext("admin", "Plugin")}</span>
    </div>
    """
  end

  defp release_installations(installations, release_id),
    do:
      Enum.filter(
        installations,
        &(&1.actual_release_id == release_id or &1.desired_release_id == release_id)
      )

  defp page_title(:upstreams), do: dgettext("navigation", "Upstreams")
  defp page_title(:marketplace), do: dgettext("admin", "Backplane Marketplace")
  defp page_title(:craft), do: dgettext("admin", "Plugin Craft")
  defp page_title(_), do: dgettext("navigation", "Catalog")

  defp page_description(:upstreams),
    do:
      dgettext(
        "admin",
        "Synchronize all plugins from upstream marketplaces and plugin repositories."
      )

  defp page_description(:marketplace),
    do:
      dgettext(
        "admin",
        "Choose plugins from your Backplane catalog and publish them to your own marketplace."
      )

  defp page_description(:craft),
    do:
      dgettext(
        "admin",
        "Create local plugins from skills and MCP endpoints, or import a plugin archive."
      )

  defp page_description(_),
    do:
      dgettext(
        "admin",
        "Browse plugins and manage their availability to agents."
      )

  defp source_title(nil), do: dgettext("admin", "Add upstream marketplace")
  defp source_title(source), do: dgettext("admin", "Edit %{name} source", name: source.name)

  @impl true
  def render(assigns) do
    ~H"""
    <div class="w-full min-w-0 space-y-6">
      <header class="flex flex-wrap items-start justify-between gap-4">
        <div>
          <div class="flex flex-wrap items-baseline gap-3">
            <h1 class="text-3xl font-bold">{if @selected, do: @plugin_labels[@selected.id], else: page_title(@live_action)}</h1>
            <span :if={@live_action == :index} class="text-sm text-on-surface-variant">{dgettext("admin", "%{count} plugins", count: length(@plugins))}</span>
          </div>
          <p :if={!@selected and @live_action != :index} class="text-sm text-on-surface-variant">{page_description(@live_action)}</p>
          <.dm_link :if={@selected} navigate={~p"/plugins"}>{dgettext("admin", "Back to catalog")}</.dm_link>
        </div>
        <.dm_btn :if={@live_action == :craft} id="add-plugin" type="button" variant="primary" navigate={~p"/plugins/craft/new"}>{dgettext("common", "Add")}</.dm_btn>
        <.dm_btn :if={@live_action == :upstreams} id="add-plugin-source" type="button" variant="primary" phx-click={JS.push("add-source") |> JS.push_focus()}>{dgettext("admin", "Add upstream")}</.dm_btn>
        <.dm_btn :if={@live_action == :marketplace} id="configure-marketplace" type="button" variant="primary" navigate={~p"/plugins/marketplace/backplane/edit"}>{dgettext("admin", "Configure marketplace")}</.dm_btn>
      </header>
      <div :if={@live_action == :index} class="space-y-4">
        <p :if={@plugins == []}>{dgettext("admin", "No plugins yet.")}</p>
        <div :if={MapSet.size(@catalog_selection) > 0} class="flex flex-wrap items-center gap-2 rounded-lg bg-surface-container px-3 py-2">
          <span role="status" class="text-sm">{dgettext("admin", "%{count} selected", count: MapSet.size(@catalog_selection))}. {dgettext("admin", "%{count} outside this page", count: catalog_hidden_count(assigns))}</span>
          <.dm_btn id="catalog-enable" size="sm" variant="outline" phx-click="catalog-enable" phx-value-enabled="true">{dgettext("admin", "Enable selected")}</.dm_btn>
          <.dm_btn id="catalog-disable" size="sm" variant="outline" phx-click="catalog-enable" phx-value-enabled="false">{dgettext("admin", "Disable selected")}</.dm_btn>
        </div>
        <div :if={@plugins != []} class="overflow-x-auto">
          <.admin_data_grid id="plugin-catalog" data={@list_page.rows} class="[&>thead]:table-header-group!" compact hover server_page
            keyword_field="q" filter_event="catalog-filter" filter_values={@catalog_filters}>
            <:col :let={plugin} label={dgettext("admin", "Plugin")} header={catalog_header(assigns)}>
              <div class="flex items-center gap-2">
                <input type="checkbox" class="checkbox checkbox-sm shrink-0" id={"catalog-select-#{plugin.id}"} data-grid-row-id={plugin.id} aria-label={dgettext("admin", "Select %{name}", name: @plugin_labels[plugin.id])} checked={MapSet.member?(@catalog_selection, plugin.id)} phx-click="catalog-selection" phx-value-id={plugin.id} />
                <.dm_link navigate={~p"/plugins/#{plugin.id}"} class="break-words font-medium">{plugin.name}</.dm_link>
              </div>
            </:col>
            <:col :let={plugin} label={dgettext("admin", "Source")} filter_field="source">
              <span class="inline-flex items-center gap-2 text-on-surface-variant"><.dm_mdi name={if Craft.local?(plugin), do: "hammer-wrench", else: "source-branch"} class="h-4 w-4 shrink-0" />
                {catalog_source(plugin, @source_names)}
              </span>
            </:col>
            <:col :let={plugin} label={dgettext("admin", "Status")} filter_field="status"
              filter_options={for enabled <- [true, false], do: %{value: to_string(enabled), label: catalog_status(enabled)}}>
              <.dm_badge variant={if plugin.enabled, do: "success", else: "neutral"}>{catalog_status(plugin.enabled)}</.dm_badge></:col>
          </.admin_data_grid>
        </div>
        <p :if={@plugins != [] and @list_page.rows == []} class="text-on-surface-variant">{dgettext("admin", "No plugins match the current filters.")}</p>
        <.pagination id="catalog-pagination" event="table-page" page={@list_page.page} page_size={@list_page.page_size} total={@list_page.total} />
      </div>

      <div :if={@live_action == :craft} class="overflow-x-auto">
        <p :if={@list_page.rows == []}>{dgettext("admin", "No local plugins yet.")}</p>
        <.admin_data_grid :if={@list_page.rows != []} id="craft-plugins" data={@list_page.rows} hover zebra pagination={false}>
          <:col :let={plugin} label={dgettext("admin", "Plugin")}><.dm_link navigate={~p"/plugins/#{plugin.id}"}>{plugin.name}</.dm_link></:col>
          <:col :let={plugin} label={dgettext("admin", "Publisher")}>{plugin.publisher}</:col>
          <:col :let={plugin} label={dgettext("common", "Actions")}>
            <.dm_tooltip :let={attrs} content={dgettext("admin", "New version")} position="bottom"><.dm_btn {attrs} id={"craft-version-#{plugin.id}"} aria-label={dgettext("admin", "Create new version of %{name}", name: plugin.name)} type="button" shape="circle" size="xs" variant="outline" navigate={~p"/plugins/craft/#{plugin.id}/versions/new"}><.dm_mdi name="source-branch-plus" class="h-4 w-4" /></.dm_btn></.dm_tooltip>
          </:col>
        </.admin_data_grid>
        <.pagination id="craft-pagination" event="table-page" page={@list_page.page} page_size={@list_page.page_size} total={@list_page.total} />
      </div>

      <div :if={@marketplace} class="space-y-6">
        <section id={"plugin-marketplace-#{@marketplace.id}"} class="space-y-4 rounded-lg border border-outline-variant p-4">
          <h2 class="text-lg font-semibold">{dgettext("admin", "Selected plugins")}</h2>
          <p :if={@published == []} class="text-sm text-on-surface-variant">{dgettext("admin", "No plugins available in this marketplace.")}</p>
          <ul :if={@published != []} class="list-disc pl-5 text-sm">
            <li :for={release <- @published}>{release.name} · {release_label(release)} · {release.source_name}</li>
          </ul>
          <div :for={endpoint <- marketplace_urls(@marketplace)} class="space-y-1">
            <h3 class="font-medium">{endpoint.client}</h3>
            <div class="flex min-w-0 items-start gap-2">
              <code class="min-w-0 flex-1 break-all text-xs">{endpoint.url}</code>
              <.dm_tooltip :let={attrs} content={dgettext("admin", "Copy URL")} position="bottom">
                <.dm_btn {attrs} id={"copy-marketplace-#{@marketplace.id}-#{endpoint.client}"} type="button" size="xs" shape="circle" variant="ghost" aria-label={"Copy #{endpoint.client} URL for #{@marketplace.slug}"} phx-click={JS.dispatch("phx:copy-to-clipboard", detail: %{text: endpoint.url})}><.dm_mdi name="content-copy" class="h-4 w-4" /></.dm_btn>
              </.dm_tooltip>
            </div>
            <p class="text-xs text-on-surface-variant">{endpoint.guidance}</p>
          </div>
        </section>
      </div>

      <.dm_card :if={@live_action == :show}>
        <:title>{dgettext("admin", "Version history")}</:title>
        <p :if={@releases == []}>{dgettext("admin", "No candidates or published releases.")}</p>
        <div :for={release <- @list_page.rows} id={"plugin-release-" <> release.id} class="border-b border-outline-variant py-4 space-y-3">
          <p class="font-semibold">{release_label(release)}</p>
          <.dm_badge variant={if release.published_at, do: "success", else: "secondary"}>{if release.published_at, do: dgettext("admin", "Published"), else: dgettext("admin", "Candidate")}</.dm_badge>
          <p :for={channel <- Enum.filter(@channels, &(&1.release_id == release.id))} class="text-sm font-medium text-primary">{dgettext("admin", "Selected for channel: %{name}", name: channel.name)}</p>
          <details id={"plugin-validation-" <> release.id} class="space-y-2">
            <summary class="cursor-pointer">{dgettext("admin", "Source and package validation")}</summary>
            <dl class="text-sm break-all"><dt>{dgettext("admin", "Artifact SHA-256")}</dt><dd>{release.artifact_digest}</dd><dt>{dgettext("admin", "Source commit")}</dt><dd>{release.source_commit || dgettext("admin", "Uploaded / composed")}</dd></dl>

            <h3 class="font-semibold">{dgettext("admin", "Package validation")}</h3>
            <p :if={release.diagnostics == []} class="text-sm">{dgettext("admin", "No package validation diagnostics.")}</p>
            <p :for={diagnostic <- release.diagnostics} class="text-sm">{diagnostic["severity"]} · {diagnostic["code"]} · {diagnostic["path"]}: {diagnostic["message"]}</p>
          </details>
          <% report = PluginTablePage.page(release_installations(@installations, release.id), Map.get(@report_pages, release.id, %{})) %>
          <details id={"plugin-actual-state-" <> release.id} class="space-y-2">
            <summary class="cursor-pointer">{dgettext("admin", "Actual consumer state")}</summary>
            <p :if={report.rows == []} class="text-sm">{dgettext("admin", "No consumer reports for this release.")}</p>
            <div :if={report.rows != []} class="overflow-x-auto" role="region" aria-label={dgettext("admin", "Consumer component reports")} tabindex="0">
              <.admin_data_grid id={"plugin-component-reports-" <> release.id} data={report.rows} style="min-width: 48rem" zebra pagination={false}>
                <:col :let={installation} label={dgettext("admin", "Target")}>{installation.target}</:col>
                <:col :let={installation} label={dgettext("admin", "Actual release")}>{installation.actual_release_id || dgettext("admin", "Not reported")}</:col>
                <:col :let={installation} label={dgettext("admin", "State")}>{installation.status}</:col>
                <:col :let={installation} label={dgettext("admin", "Components")}><pre class="text-xs whitespace-pre-wrap">{Formata.JSON.encode!(installation.components, pretty: true)}</pre></:col>
              </.admin_data_grid>
            </div>
            <.pagination id={"reports-#{release.id}-pagination"} event={"report-page-#{release.id}"} page={report.page} page_size={report.page_size} total={report.total} />
          </details>
          <details><summary class="cursor-pointer" phx-click="inspect-package" phx-value-id={release.id}>{dgettext("admin", "Manifest, components and diagnostics (JSON)")}</summary><pre :if={@release_details[release.id]} class="text-xs whitespace-pre-wrap break-all">{Formata.JSON.encode!(%{manifest: release.manifest, diagnostics: release.diagnostics, provenance: release.provenance, components: @release_details[release.id]}, pretty: true)}</pre></details>
        </div>
        <.pagination id="releases-pagination" event="table-page" page={@list_page.page} page_size={@list_page.page_size} total={@list_page.total} />
        <details :if={@releases != []} id="plugin-global-channels" class="mt-4 space-y-3">
          <summary class="cursor-pointer font-semibold">{dgettext("admin", "Manage global channels")}</summary>
          <p class="text-sm">{dgettext("admin", "Choose a version to publish or roll back a global channel.")}</p>
          <.form for={to_form(%{}, as: :release)} id="plugin-global-channel-form" phx-submit="publish" class="flex flex-wrap items-end gap-3">
            <.dm_input name="release[channel]" label={dgettext("admin", "Channel")} value="stable" required />
            <.dm_select name="release[id]" label={dgettext("admin", "Version")} options={Enum.map(@releases, &{&1.id, release_label(&1)})} value={Enum.find_value(@channels, hd(@releases).id, &(&1.name == "stable" && &1.release_id))} />
            <.dm_btn type="submit" variant="secondary">{dgettext("admin", "Update channel")}</.dm_btn>
          </.form>
        </details>
      </.dm_card>

      <details :if={@live_action == :show} class="min-w-0 space-y-2">
        <summary class="cursor-pointer font-semibold">{dgettext("admin", "Client support")}</summary>
        <p class="text-sm text-on-surface-variant">{dgettext("admin", "Package validation, client capabilities and actual component state are separate results.")}</p>
        <div class="overflow-x-auto" role="region" aria-label={dgettext("admin", "Client support table")} tabindex="0">
          <% support = PluginTablePage.page(compatibility_rows(), @support_page) %>
          <.admin_data_grid id="plugin-client-support" data={support.rows} style="min-width: 48rem" zebra pagination={false}>
            <:col :let={row} label={dgettext("admin", "Client")}>{row.client}</:col>
            <:col :let={row} label={dgettext("admin", "Skills and MCP")}>{row.portable}</:col>
            <:col :let={row} label={dgettext("admin", "Extensions")}>{row.extensions}</:col>
            <:col :let={row} label={dgettext("admin", "Evidence and limits")}>{row.evidence}</:col>
          </.admin_data_grid>
          <.pagination id="client-support-pagination" event="support-page" page={support.page} page_size={support.page_size} total={support.total} />
        </div>
      </details>

      <div :if={@live_action == :upstreams} class="space-y-6">
        <section class="space-y-4" aria-labelledby="builtin-marketplaces-heading">
          <h2 id="builtin-marketplaces-heading" class="text-xl font-semibold">{dgettext("admin", "Built-in upstream marketplaces")}</h2>
          <div class="grid min-w-0 grid-cols-1 gap-4 xl:grid-cols-2">
            <section :for={preset <- @builtin_sources} id={"plugin-preset-#{preset.id}"} class="min-w-0 space-y-3 rounded-lg border border-outline-variant p-4">
              <div class="flex flex-wrap items-start justify-between gap-3">
                <div class="min-w-0">
                  <h3 class="font-semibold">{preset.name}</h3>
                  <p class="text-sm text-on-surface-variant">{preset.description}</p>
                </div>
                <.dm_btn id={"sync-preset-#{preset.id}"} type="button" variant="outline" phx-click="sync-preset" phx-value-id={preset.id}>{dgettext("admin", "Sync all plugins")}</.dm_btn>
              </div>
              <p class="break-all text-xs text-on-surface-variant">{preset.url}</p>
            </section>
          </div>
        </section>
        <section class="space-y-4" aria-labelledby="configured-marketplaces-heading">
          <h2 id="configured-marketplaces-heading" class="text-xl font-semibold">{dgettext("admin", "Configured upstreams")}</h2>
          <p :if={@sources == []} class="text-on-surface-variant">{dgettext("admin", "Choose a built-in marketplace or add a repository to fetch its plugins.")}</p>
        <div :if={@sources != []} class="overflow-x-auto">
          <.admin_data_grid id="plugin-sources" data={@list_page.rows} hover zebra pagination={false}>
            <:col :let={source} label={dgettext("admin", "Source")}>
              <span class="font-medium">{source.name}</span>
              <p class="max-w-lg break-all text-xs text-on-surface-variant">{source.url} · {source.ref} · {source.path}</p>
              <pre :if={source.diagnostics != []} class="max-w-lg whitespace-pre-wrap break-all text-xs">{Formata.JSON.encode!(source.diagnostics, pretty: true)}</pre>
            </:col>
            <:col :let={source} label={dgettext("admin", "Status")}>
              <p>{source.status}</p>
              <p class="text-xs">{dgettext("admin", "Priority %{priority}", priority: source.priority)}</p>
              <p class="text-xs">{if source.enabled, do: dgettext("admin", "Scheduled every %{seconds} seconds", seconds: source.interval_seconds), else: dgettext("admin", "Source and plugins disabled")}</p>
              <p class="text-xs text-on-surface-variant">{dgettext("admin", "Last success: %{success}", success: source.last_success_at || dgettext("common", "Never"))}</p>
            </:col>
            <:col :let={source} label={dgettext("common", "Actions")}>
              <div id={"plugin-source-#{source.id}"} class="flex gap-2">
                <.dm_tooltip :let={attrs} content={dgettext("common", "Edit")} position="bottom">
                  <.dm_btn {attrs} id={"edit-source-#{source.id}"} type="button" size="xs" shape="circle" variant="outline" aria-label={"Edit #{source.name} source"} phx-click={JS.push("edit-source", value: %{id: source.id}) |> JS.push_focus()}><.dm_mdi name="pencil" class="h-4 w-4" /></.dm_btn>
                </.dm_tooltip>
                <.dm_tooltip :let={attrs} content={if source.enabled, do: dgettext("common", "Disable"), else: dgettext("common", "Enable")} position="bottom">
                  <.dm_btn {attrs} id={"toggle-source-#{source.id}"} type="button" size="xs" shape="circle" variant="outline" aria-label={"#{if source.enabled, do: "Disable", else: "Enable"} #{source.name} source"} phx-click="toggle-source" phx-value-id={source.id}><.dm_mdi name={if source.enabled, do: "pause", else: "play"} class="h-4 w-4" /></.dm_btn>
                </.dm_tooltip>
                <.dm_tooltip :let={attrs} content={dgettext("admin", "Sync now")} position="bottom">
                  <.dm_btn {attrs} id={"sync-source-#{source.id}"} type="button" size="xs" shape="circle" variant="outline" aria-label={"Sync #{source.name} source"} phx-click="sync-source" phx-value-id={source.id} disabled={not source.enabled or source.id in @busy}><.dm_mdi name="sync" class={["h-4 w-4", source.id in @busy && "motion-safe:animate-spin"]} /></.dm_btn>
                </.dm_tooltip>
                <.dm_tooltip :let={attrs} content={dgettext("common", "Delete")} position="bottom">
                  <.dm_btn {attrs} id={"delete-source-#{source.id}"} type="button" size="xs" shape="circle" variant="error" aria-label={"Delete #{source.name} source"} phx-click="delete-source" phx-value-id={source.id} confirm={"Delete #{source.name}, its plugins and all their versions?"}><.dm_mdi name="delete" class="h-4 w-4" /></.dm_btn>
                </.dm_tooltip>
              </div>
            </:col>
          </.admin_data_grid>
        </div>
        <.pagination id="sources-pagination" event="table-page" page={@list_page.page} page_size={@list_page.page_size} total={@list_page.total} />
        </section>
      </div>

      <.dm_modal :if={@modal != nil} id="plugin-modal" size="xl" phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()}>
        <:title>{source_title(@editing_source)}</:title>
        <:body>
          <p :if={@form_error} id="plugin-form-error" role="alert" class="mb-4 text-sm text-error">{@form_error}</p>
          <.form :if={@modal == :source} for={@source_form} id="plugin-source-form" phx-submit="save-source" phx-change="change-source" class="space-y-4">
            <.dm_input field={@source_form[:name]} label={dgettext("common", "Name")} required autofocus />
            <.dm_input field={@source_form[:url]} label={dgettext("admin", "GitHub repository URL")} required />
            <.outbound_proxy_select field={@source_form[:outbound_proxy_id]} />
            <.dm_input field={@source_form[:ref]} label={dgettext("admin", "Branch, tag or commit")} value={@source_form[:ref].value || "HEAD"} required />
            <.dm_input field={@source_form[:path]} label={dgettext("admin", "Marketplace manifest path (optional)")} helper={dgettext("admin", "Leave empty to discover the marketplace manifest. For a plugin repository, enter its plugin directory.")} />
            <.dm_select field={@source_form[:kind]} label={dgettext("admin", "Source type")} value={@source_form[:kind].value || "marketplace"} options={[{"marketplace", dgettext("admin", "Plugin marketplace")}, {"plugin", dgettext("admin", "Single plugin repository / subdirectory")}]} />
            <.dm_select field={@source_form[:credential_name]} label={dgettext("admin", "Vault credential (optional)")} prompt={dgettext("admin", "Public repository")} options={@credentials} />
            <.dm_input field={@source_form[:priority]} type="number" label={dgettext("admin", "Source priority")} helper={dgettext("admin", "Lower numbers win when selected plugins share a name. Local plugins have priority 100 and win ties.")} value={@source_form[:priority].value || 100} min="0" required />
            <.dm_input field={@source_form[:interval_seconds]} type="number" label={dgettext("admin", "Sync interval (seconds, minimum 60)")} value={@source_form[:interval_seconds].value || 300} min="60" />
            <.dm_checkbox field={@source_form[:auto_publish]} label={dgettext("admin", "Automatically publish valid synchronized candidates")} checked={@source_form[:auto_publish].value in [true, "true"]} />
            <div class="flex gap-2">
              <.dm_btn type="submit" variant="primary" phx-disable-with={dgettext("common", "Saving...")}>{dgettext("admin", "Save source")}</.dm_btn>
              <.dm_btn type="button" variant="ghost" command="close" commandfor="plugin-modal">{dgettext("common", "Cancel")}</.dm_btn>
            </div>
          </.form>
        </:body>
      </.dm_modal>
    </div>
    """
  end
end
