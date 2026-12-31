defmodule Backplane.Admin.PluginsLive do
  @moduledoc "Plugin candidates, immutable releases, sources and consumer distribution."
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.OutboundProxySelect
  import Backplane.Admin.Components.Pagination
  alias Backplane.Admin.Components.GridQuery
  alias Backplane.Admin.PluginContents
  alias Backplane.Admin.PluginDiagnostics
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
       sources: [],
       selected: nil,
       modal: nil,
       preview: nil,
       form_error: nil,
       marketplace: nil,
       catalog_selection: MapSet.new(),
       list_filters: %{"q" => ""},
       list_page: PluginTablePage.page([]),
       source_form: to_form(%{}, as: :source),
       editing_source: nil,
       diagnostics_source: nil,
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

    selected = if socket.assigns.live_action == :show, do: Plugins.get_plugin(params["id"])

    if socket.assigns.live_action == :show and is_nil(selected),
      do: raise(Ecto.NoResultsError, queryable: Backplane.Plugins.Plugin)

    {:noreply,
     socket
     |> reset_modal()
     |> assign(
       current_path: path,
       selected: selected,
       release_id: params["release_id"],
       focus_source: params["source_id"],
       catalog_selection: MapSet.new(),
       list_filters: %{"q" => ""},
       list_page: PluginTablePage.page([])
     )
     |> reload()
     |> focus_source()}
  end

  defp focus_source(%{assigns: %{live_action: :upstreams, focus_source: id}} = socket)
       when is_binary(id) do
    rows = upstream_rows(socket.assigns.sources)

    case Enum.find_index(rows, &(&1.source_id == id)) do
      nil ->
        socket

      index ->
        paginate(socket, %{
          socket.assigns.list_page
          | page: div(index, socket.assigns.list_page.page_size) + 1
        })
    end
  end

  defp focus_source(socket), do: socket

  @impl true
  def handle_event("table-page", %{"refresh" => "true"}, socket), do: {:noreply, reload(socket)}

  def handle_event("table-page", params, socket) do
    request = PluginTablePage.request(socket.assigns.list_page, params)
    {:noreply, paginate(socket, request)}
  end

  def handle_event("catalog-filter", params, %{assigns: %{live_action: :index}} = socket) do
    filters =
      params
      |> GridQuery.filters(~w(q), ~w(source status))
      |> Map.put_new("q", "")

    {:noreply,
     socket
     |> assign(list_filters: filters)
     |> paginate(%{socket.assigns.list_page | page: 1})}
  end

  def handle_event("table-filter", params, %{assigns: %{live_action: action}} = socket)
      when action in [:marketplace, :upstreams] do
    fields = if action == :marketplace, do: ~w(source), else: ~w(builtin status sync)
    filters = GridQuery.filters(params, [], fields)

    {:noreply,
     socket |> assign(list_filters: filters) |> paginate(%{socket.assigns.list_page | page: 1})}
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
    case MapSet.to_list(socket.assigns.catalog_selection) do
      [] -> {:noreply, socket}
      ids -> preview(socket, {:plugins, ids, value == "true"})
    end
  end

  def handle_event(
        "confirm-impact",
        params,
        %{assigns: %{preview: %{action: action} = preview}} = socket
      ) do
    revoke? = match?({:delete_source, _}, action) and params["revoke"] == "true"

    case Marketplaces.apply_change(preview, revoke: revoke?) do
      {:ok, result} ->
        Backplane.Admin.MarketplacePreview.record(preview)

        if revoke?,
          do:
            Backplane.Admin.Audit.record(
              "plugin_source.revoke",
              "plugin_source",
              elem(action, 1).id
            )

        message =
          case action do
            {:plugins, _, _} ->
              dgettext("admin", "%{count} plugins updated", count: result)

            {:delete_source, _} ->
              dgettext("admin", "Source and its plugins removed")

            {:source, _, %{enabled: false}} ->
              dgettext("admin", "Source and its plugins disabled")

            {:source, _, %{enabled: true}} ->
              dgettext("admin", "Source enabled. Enable its plugins in Catalog.")

            _ ->
              dgettext("admin", "Plugin source saved")
          end

        socket = socket |> reset_modal() |> assign(catalog_selection: MapSet.new())
        finish(socket, {:ok, result}, message)

      {:error, {:conflict, next}} ->
        {:noreply,
         socket
         |> assign(preview: next)
         |> put_flash(
           :error,
           dgettext("errors", "The impact changed. Review the updated preview before confirming.")
         )}

      _ ->
        {:noreply,
         socket
         |> reset_modal()
         |> reload()
         |> put_flash(
           :error,
           dgettext(
             "errors",
             "The source or selected plugins changed. Review the current state and try again."
           )
         )}
    end
  end

  def handle_event("confirm-impact", _, socket), do: {:noreply, socket}

  def handle_event("pause-source", %{"id" => id, "paused" => value}, socket)
      when value in ["true", "false"] do
    with %Source{} = source <- Plugins.get_source(id),
         {:ok, updated} <- Plugins.update_source(source, %{sync_paused: value == "true"}) do
      Backplane.Admin.Audit.record("plugin.sync_pause", "plugin_source", id)

      message =
        if updated.sync_paused,
          do: dgettext("admin", "Sync paused. Published plugins remain available."),
          else: dgettext("admin", "Sync resumed")

      finish(socket, {:ok, updated}, message)
    else
      _ -> finish(socket, {:error, :not_found}, "")
    end
  end

  def handle_event("connect-marketplace", _, %{assigns: %{live_action: :marketplace}} = socket) do
    {:noreply, assign(socket, modal: :marketplace_access)}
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
    with preset when not is_nil(preset) <- Enum.find(Presets.list(), &(&1.id == id)),
         {:ok, source} <- Presets.open_source(preset) do
      start_sync(reload(socket), source.id)
    else
      _ ->
        {:noreply,
         put_flash(socket, :error, dgettext("errors", "Marketplace could not be added"))}
    end
  end

  def handle_event("toggle-preset", %{"id" => id}, socket) do
    with preset when not is_nil(preset) <- Enum.find(Presets.list(), &(&1.id == id)),
         {:ok, source} <- Presets.open_source(preset, %{enabled: false}) do
      if source.enabled,
        do: preview(socket, {:source, source, %{enabled: false}}),
        else: finish(socket, {:ok, source}, dgettext("admin", "Source and its plugins disabled"))
    else
      _ ->
        {:noreply,
         put_flash(socket, :error, dgettext("errors", "Marketplace could not be added"))}
    end
  end

  def handle_event("cancel", _, socket),
    do: {:noreply, reset_modal(socket)}

  def handle_event("inspect-diagnostics", %{"id" => id}, socket) do
    case Plugins.get_source(id) do
      nil ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Source not found"))}

      source ->
        {:noreply,
         socket
         |> reset_modal()
         |> assign(modal: :diagnostics, diagnostics_source: source)}
    end
  end

  def handle_event("edit-source", %{"id" => id}, socket) do
    case Plugins.get_source(id) do
      nil ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Source not found"))}

      source ->
        fields =
          ~w(name url ref path kind credential_name outbound_proxy_id auto_publish interval_seconds priority)a

        params = Map.new(fields, fn field -> {to_string(field), Map.get(source, field)} end)

        params =
          Map.put(
            params,
            "repository_credentials",
            Formata.JSON.encode!(source.repository_credentials)
          )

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
        ~w(name url ref path kind credential_name repository_credentials outbound_proxy_id auto_publish interval_seconds priority)
      )

    attrs =
      Map.update(attrs, "credential_name", nil, fn value ->
        if value == "", do: nil, else: value
      end)

    result =
      case socket.assigns.editing_source do
        %Source{} = source -> Marketplaces.preview_change({:source, source, attrs})
        nil -> Plugins.create_source(attrs)
      end

    case result do
      {:ok, %{action: _} = preview} ->
        {:noreply,
         assign(socket,
           modal: :impact,
           preview: preview,
           source_form: to_form(attrs, as: :source)
         )}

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

      {:error, :stale_source} ->
        {:noreply,
         assign(socket,
           source_form: to_form(attrs, as: :source),
           form_error: dgettext("errors", "This source has changed. Reopen it before saving.")
         )}

      {:error, %Ecto.Changeset{} = changeset} ->
        form = to_form(attrs, as: :source, errors: changeset.errors)

        {:noreply,
         assign(socket,
           source_form: form,
           form_error: dgettext("errors", "Check the source settings and credential references.")
         )}
    end
  end

  def handle_event("toggle-source", %{"id" => id}, socket) do
    case Plugins.get_source(id) do
      nil ->
        finish(socket, {:error, :not_found}, "")

      source ->
        preview(socket, {:source, source, %{enabled: not source.enabled}})
    end
  end

  def handle_event("delete-source", %{"id" => id}, socket) do
    case Plugins.get_source(id) do
      nil ->
        finish(socket, {:error, :not_found}, "")

      source ->
        if Presets.builtin?(source) do
          {:noreply,
           put_flash(
             socket,
             :error,
             dgettext("errors", "Built-in upstreams cannot be deleted.")
           )}
        else
          preview(socket, {:delete_source, source})
        end
    end
  end

  def handle_event("sync-source", %{"id" => id}, socket), do: start_sync(socket, id)

  defp preview(socket, action) do
    case Marketplaces.preview_change(action) do
      {:ok, preview} ->
        {:noreply, socket |> reset_modal() |> assign(modal: :impact, preview: preview)}

      {:error, :source_disabled} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("errors", "Enable the upstream before enabling its plugins.")
         )}

      _ ->
        finish(socket, {:error, :invalid}, "")
    end
  end

  defp impact_title({:plugins, ids, true}),
    do: dgettext("admin", "Enable %{count} plugins", count: length(ids))

  defp impact_title({:plugins, ids, false}),
    do: dgettext("admin", "Disable %{count} plugins", count: length(ids))

  defp impact_title({:delete_source, source}),
    do: dgettext("admin", "Delete %{name}, all its plugins and versions", name: source.name)

  defp impact_title({:source, source, %{enabled: false}}),
    do: dgettext("admin", "Disable %{name} and its plugins", name: source.name)

  defp impact_title({:source, source, %{enabled: true}}),
    do: dgettext("admin", "Enable %{name} without re-enabling its plugins", name: source.name)

  defp impact_title({:source, source, _}),
    do: dgettext("admin", "Save changes to %{name}", name: source.name)

  defp upstream_rows(sources) do
    {builtin, custom} =
      Enum.flat_map_reduce(Presets.list(), sources, fn preset, remaining ->
        {matches, rest} = Enum.split_with(remaining, &Presets.matches?(preset, &1))

        rows =
          if matches == [],
            do: [preset_row(preset)],
            else: Enum.map(matches, &source_row(&1, preset))

        {rows, rest}
      end)

    builtin ++ Enum.map(custom, &source_row(&1, nil))
  end

  defp preset_row(preset) do
    %{
      key: preset.id,
      preset_id: preset.id,
      source_id: nil,
      builtin: true,
      persisted: false,
      name: preset.name,
      description: preset.description,
      url: preset.url,
      ref: preset.ref,
      path: preset.path,
      status: nil,
      priority: nil,
      enabled: true,
      interval_seconds: nil,
      last_success_at: nil,
      diagnostics: []
    }
  end

  defp upstream_text(value) when value in [nil, ""], do: "—"
  defp upstream_text(value), do: value

  defp sync_value(_status, false), do: "not_synced"
  defp sync_value(status, true) when status in [nil, ""], do: "unknown"
  defp sync_value(status, true), do: status

  defp sync_options(sources) do
    statuses = Enum.uniq(~w(pending synced partial failed) ++ Enum.map(sources, & &1.status))

    [{nil, false} | Enum.map(statuses, &{&1, true})]
    |> Enum.map(fn {status, persisted} ->
      {_variant, label} = PluginDiagnostics.sync_status_badge(status, persisted)
      {sync_value(status, persisted), label}
    end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> enum_options()
  end

  defp upstream_schedule(%{enabled: false}),
    do: dgettext("admin", "Source and plugins disabled")

  defp upstream_schedule(%{sync_paused: true}), do: dgettext("admin", "Sync paused")

  defp upstream_schedule(%{interval_seconds: seconds})
       when is_integer(seconds) and rem(seconds, 3_600) == 0 do
    dngettext(
      "admin",
      "Scheduled every hour",
      "Scheduled every %{count} hours",
      div(seconds, 3_600)
    )
  end

  defp upstream_schedule(row),
    do: dgettext("admin", "Scheduled every %{seconds} seconds", seconds: row.interval_seconds)

  defp source_row(source, preset) do
    %{
      key: source.id,
      preset_id: preset && preset.id,
      source_id: source.id,
      builtin: not is_nil(preset),
      persisted: true,
      name: source.name,
      description: preset && preset.description,
      url: source.url,
      ref: source.ref,
      path: source.path,
      status: source.status,
      priority: source.priority,
      enabled: source.enabled,
      sync_paused: source.sync_paused,
      interval_seconds: source.interval_seconds,
      last_success_at: source.last_success_at,
      diagnostics: source.diagnostics
    }
  end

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
      preview: nil,
      form_error: nil,
      editing_source: nil,
      diagnostics_source: nil,
      source_form: to_form(%{}, as: :source)
    )
  end

  defp reload(%{assigns: %{live_action: :show, selected: plugin}} = socket) do
    release =
      case socket.assigns.release_id do
        nil -> Plugins.get_detail_release(plugin.id)
        id -> Plugins.get_detail_release!(plugin.id, id)
      end

    source = plugin.source_id && Plugins.get_source(plugin.source_id)
    manifest = if release, do: release.manifest, else: %{}

    metadata = [
      {dgettext("admin", "Version"), release && release.upstream_version},
      {dgettext("admin", "Source"), if(source, do: source.name, else: plugin.publisher)},
      {dgettext("admin", "Author"), get_in(manifest, ["author", "name"])},
      {dgettext("admin", "License"), manifest["license"]},
      {dgettext("admin", "Homepage"), manifest["homepage"]},
      {dgettext("admin", "Repository"), manifest["repository"]},
      {dgettext("admin", "Keywords"), Enum.join(manifest["keywords"] || [], ", ")}
    ]

    assign(socket,
      detail_name: manifest["name"] || plugin.name,
      description: manifest["description"],
      builds: if(release, do: Backplane.Plugins.Builds.list(release.id), else: []),
      contents: if(release, do: PluginContents.read(release), else: :no_release),
      metadata: Enum.reject(metadata, fn {_label, value} -> value in [nil, ""] end)
    )
  end

  defp reload(socket) do
    plugins = Plugins.list_plugins()
    sources = Plugins.list_sources()
    source_names = Map.new(sources, &{&1.id, &1.name})
    plugin_labels = Map.new(plugins, &{&1.id, plugin_label(&1, source_names)})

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

    {modal, diagnostics_source} =
      case {socket.assigns.modal, socket.assigns.diagnostics_source} do
        {:diagnostics, %Source{id: id}} ->
          case Enum.find(sources, &(&1.id == id)) do
            nil -> {nil, nil}
            updated -> {:diagnostics, updated}
          end

        other ->
          other
      end

    assign(socket,
      plugins: plugins,
      plugin_labels: plugin_labels,
      source_names: source_names,
      sources: sources,
      marketplace: marketplace,
      published: published,
      modal: modal,
      diagnostics_source: diagnostics_source,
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
        :index ->
          catalog_rows(socket.assigns)

        :craft ->
          Enum.filter(socket.assigns.plugins, &Craft.local?/1)

        :marketplace ->
          matching_rows(
            socket.assigns.published,
            socket.assigns.list_filters["source"],
            & &1.source_name
          )

        :upstreams ->
          socket.assigns.sources
          |> upstream_rows()
          |> matching_rows(socket.assigns.list_filters["builtin"], &to_string(&1.builtin))
          |> matching_rows(socket.assigns.list_filters["status"], &to_string(&1.enabled))
          |> matching_rows(
            socket.assigns.list_filters["sync"],
            &sync_value(&1.status, &1.persisted)
          )

        _ ->
          []
      end

    assign(socket, list_page: PluginTablePage.page(rows, request))
  end

  defp matching_rows(rows, nil, _value), do: rows

  defp matching_rows(rows, selection, value) do
    choices = GridQuery.enum_values(selection)
    Enum.filter(rows, &(value.(&1) in choices))
  end

  defp catalog_rows(assigns) do
    %{"q" => q} = filters = assigns.list_filters
    keyword = catalog_text(String.trim(q))
    sources = Enum.map(GridQuery.enum_values(filters["source"]), &catalog_text/1)
    statuses = GridQuery.enum_values(filters["status"])

    Enum.filter(assigns.plugins, fn plugin ->
      source = catalog_source(plugin, assigns.source_names)
      status = to_string(plugin.enabled)

      (sources == [] or catalog_text(source) in sources) and
        (statuses == [] or status in statuses) and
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

  defp plugin_label(plugin, source_names) do
    if Craft.local?(plugin) do
      plugin.identity
    else
      Map.get(source_names, plugin.source_id, plugin.publisher) <> "/" <> plugin.name
    end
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

  defp page_title(:upstreams), do: dgettext("navigation", "Upstreams")
  defp page_title(:marketplace), do: dgettext("admin", "Backplane Marketplace")
  defp page_title(:craft), do: dgettext("admin", "Plugin Craft")
  defp page_title(_), do: dgettext("navigation", "Catalog")

  defp page_description(:upstreams),
    do:
      dgettext(
        "admin",
        "Synchronize all plugins from upstream marketplaces and plugin repositories. Built-in marketplaces stay in this list and can be disabled, not deleted."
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

  defp content_name(assigns) do
    ~H"""
    {@entry.name}
    <.dm_badge :if={@entry[:transport]} size="sm" variant="neutral" class="ml-1 align-middle">
      {@entry.transport}
    </.dm_badge>
    """
  end

  defp diagnostic_icon_class("failed"), do: "text-error"
  defp diagnostic_icon_class("partial"), do: "text-warning"
  defp diagnostic_icon_class(_), do: "text-on-surface-variant"

  defp source_diagnostics_modal(assigns) do
    groups = PluginDiagnostics.summarize(assigns.source.diagnostics)
    raw_json = PluginDiagnostics.encode_json(assigns.source.diagnostics)
    {sync_variant, sync_label} = PluginDiagnostics.sync_status_badge(assigns.source.status, true)
    total = length(assigns.source.diagnostics)

    assigns =
      assign(assigns,
        groups: groups,
        raw_json: raw_json,
        sync_variant: sync_variant,
        sync_label: sync_label,
        total: total
      )

    ~H"""
    <.dm_modal
      id="source-diagnostics-modal"
      size="xl"
      phx-hook="OpenAIServiceModal"
      phx-remove={JS.pop_focus()}
      close_label={dgettext("common", "Close")}
    >
      <:title>{dgettext("admin", "%{name} diagnostics", name: @source.name)}</:title>
      <:body class="space-y-5">
        <dl class="grid gap-3 rounded-lg bg-surface-container p-3.5 text-sm sm:grid-cols-2 lg:grid-cols-4">
          <div class="min-w-0 space-y-1">
            <dt class="text-xs text-on-surface-variant">{dgettext("admin", "Sync")}</dt>
            <dd><.dm_badge variant={@sync_variant} size="sm">{@sync_label}</.dm_badge></dd>
          </div>
          <div class="min-w-0 space-y-1">
            <dt class="text-xs text-on-surface-variant">{dgettext("admin", "Diagnostics")}</dt>
            <dd class="font-medium text-on-surface">
              {dngettext("admin", "%{count} issue", "%{count} issues", @total, count: @total)}
            </dd>
          </div>
          <div class="min-w-0 space-y-1">
            <dt class="text-xs text-on-surface-variant">{dgettext("admin", "Last attempt")}</dt>
            <dd class="text-on-surface">
              <.local_time :if={@source.last_attempt_at} id={"diag-last-attempt-#{@source.id}"} datetime={@source.last_attempt_at} />
              <span :if={!@source.last_attempt_at} class="text-on-surface-variant">{dgettext("common", "Never")}</span>
            </dd>
          </div>
          <div class="min-w-0 space-y-1">
            <dt class="text-xs text-on-surface-variant">{dgettext("admin", "Last success")}</dt>
            <dd class="text-on-surface">
              <.local_time :if={@source.last_success_at} id={"diag-last-success-#{@source.id}"} datetime={@source.last_success_at} />
              <span :if={!@source.last_success_at} class="text-on-surface-variant">{dgettext("common", "Never")}</span>
            </dd>
          </div>
          <div :if={@source.source_commit not in [nil, ""]} class="min-w-0 space-y-1 sm:col-span-2 lg:col-span-4">
            <dt class="text-xs text-on-surface-variant">{dgettext("admin", "Commit")}</dt>
            <dd class="font-mono text-xs text-on-surface break-all">{@source.source_commit}</dd>
          </div>
        </dl>

        <p :if={@groups == []} class="text-sm text-on-surface-variant">
          {dgettext("admin", "No sync diagnostics recorded.")}
        </p>

        <section :if={@groups != []} aria-labelledby="source-diagnostics-summary-heading" class="space-y-3">
          <div class="flex flex-wrap items-baseline justify-between gap-2">
            <h3 id="source-diagnostics-summary-heading" class="text-sm font-semibold text-on-surface">
              {dgettext("admin", "Summary")}
            </h3>
            <span class="text-xs text-on-surface-variant">
              {dngettext("admin", "%{count} issue type", "%{count} issue types", length(@groups), count: length(@groups))}
            </span>
          </div>

          <div class="space-y-3">
            <article
              :for={group <- @groups}
              class="min-w-0 space-y-2.5 rounded-lg border border-outline-variant bg-surface-container-low p-3.5"
            >
              <div class="flex flex-wrap items-start justify-between gap-2">
                <div class="min-w-0 space-y-1">
                  <div class="flex flex-wrap items-center gap-2">
                    <.dm_badge :if={group.code} variant={group.severity} size="sm" class="font-mono">
                      {group.code}
                    </.dm_badge>
                    <span class="break-words font-medium text-on-surface">
                      {group.summary || group.message || dgettext("admin", "Diagnostic")}
                    </span>
                  </div>
                  <p :if={group.summary && group.message && group.summary != group.message} class="break-all font-mono text-xs text-on-surface-variant">
                    {group.message}
                  </p>
                </div>
                <.dm_badge variant="neutral" size="sm" class="shrink-0">
                  {dngettext("admin", "%{count} occurrence", "%{count} occurrences", group.count, count: group.count)}
                </.dm_badge>
              </div>

              <%= if group.entries != [] do %>
                <% {visible_entries, hidden_entries} = PluginDiagnostics.split_entries(group.entries) %>
                <div class="space-y-1.5">
                  <p class="text-xs font-medium text-on-surface-variant">
                    {dgettext("admin", "Affected entries")}
                  </p>
                  <div class="flex flex-wrap gap-1.5">
                    <code
                      :for={entry <- visible_entries}
                      class="rounded bg-surface-container px-1.5 py-0.5 font-mono text-xs text-on-surface"
                    >{entry}</code>
                  </div>
                  <details :if={hidden_entries != []} class="pt-0.5 text-xs">
                    <summary class="cursor-pointer font-medium text-primary">
                      {dngettext("admin", "Show %{count} more entry", "Show %{count} more entries", length(hidden_entries), count: length(hidden_entries))}
                    </summary>
                    <div class="mt-2 flex max-h-40 flex-wrap gap-1.5 overflow-y-auto rounded-md bg-surface-container p-2">
                      <code
                        :for={entry <- hidden_entries}
                        class="rounded bg-surface-container-high px-1.5 py-0.5 font-mono text-xs text-on-surface"
                      >{entry}</code>
                    </div>
                  </details>
                </div>
              <% else %>
                <p class="text-xs text-on-surface-variant">
                  {dgettext("admin", "Source-level sync error")}
                </p>
              <% end %>

              <div :if={group.extras != []} class="space-y-1.5">
                <p class="text-xs font-medium text-on-surface-variant">
                  {dgettext("admin", "Additional details")}
                </p>
                <div class="space-y-1.5">
                  <div
                    :for={{entry, extra} <- group.extras}
                    class="rounded-md bg-surface-container p-2 font-mono text-xs text-on-surface"
                  >
                    <span :if={entry} class="mr-2 font-semibold text-on-surface-variant">{entry}:</span>
                    <span class="break-all">{Formata.JSON.encode!(extra)}</span>
                  </div>
                </div>
              </div>
            </article>
          </div>
        </section>

        <details :if={@total > 0} id="source-diagnostics-raw" class="rounded-lg border border-outline-variant bg-surface-container-low p-3">
          <summary class="cursor-pointer text-sm font-medium text-on-surface">
            {dgettext("admin", "Raw JSON")}
          </summary>
          <pre id="source-diagnostics-json" class="mt-3 max-h-64 overflow-auto whitespace-pre-wrap break-all rounded-md bg-surface-container p-3 font-mono text-xs text-on-surface">{@raw_json}</pre>
        </details>
      </:body>
      <:footer>
        <.dm_btn
          :if={@total > 0}
          id="copy-source-diagnostics"
          type="button"
          size="sm"
          variant="outline"
          phx-click={JS.dispatch("phx:copy-to-clipboard", detail: %{text: @raw_json})}
        >
          <.dm_icon name="ui:copy" class="h-4 w-4" />
          <span>{dgettext("admin", "Copy JSON")}</span>
        </.dm_btn>
        <.dm_btn type="button" size="sm" variant="ghost" command="close" commandfor="source-diagnostics-modal">
          {dgettext("common", "Close")}
        </.dm_btn>
      </:footer>
    </.dm_modal>
    """
  end

  defp marketplace_access(assigns) do
    assigns =
      assign(assigns,
        git_url: Backplane.WebOrigins.api_url("/marketplaces/#{assigns.slug}")
      )

    ~H"""
    <.dm_modal id="marketplace-access" size="lg" phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()}>
      <:title>{dgettext("admin", "Connect a client")}</:title>
      <:body class="space-y-5">
        <section aria-labelledby="marketplace-git-heading" class="space-y-2">
          <h3 id="marketplace-git-heading" class="font-semibold">{dgettext("admin", "Marketplace Git URL")}</h3>
          <div class="flex min-w-0 items-center gap-2">
            <code class="min-w-0 break-all text-sm">{@git_url}</code>
            <.dm_tooltip :let={attrs} content={dgettext("admin", "Copy URL")} position="bottom">
              <.dm_btn {attrs} id="copy-marketplace-url" type="button" size="sm" shape="circle" variant="ghost" aria-label={dgettext("admin", "Copy marketplace Git URL")} phx-click={JS.dispatch("phx:copy-to-clipboard", detail: %{text: @git_url})}>
                <.dm_icon name="ui:copy" class="size-4" />
              </.dm_btn>
            </.dm_tooltip>
          </div>
          <p class="text-sm text-on-surface-variant">{dgettext("admin", "Every agent adds this one repository and reads its own index.")}</p>
        </section>
        <dl class="space-y-3 text-sm">
          <div>
            <dt class="font-semibold">Codex</dt>
            <dd><code class="break-words">.agents/plugins/marketplace.json</code><br /><code class="break-words">codex plugin marketplace add &lt;git-url&gt;</code><br /><code class="break-words">codex plugin add &lt;plugin-name&gt;@{@slug}</code></dd>
          </div>
          <div>
            <dt class="font-semibold">Claude Code</dt>
            <dd><code class="break-words">.claude-plugin/marketplace.json</code><br /><code class="break-words">/plugin marketplace add &lt;git-url&gt;</code><br /><code class="break-words">/plugin install &lt;plugin-name&gt;@{@slug}</code></dd>
          </div>
          <div>
            <dt class="font-semibold">Cursor</dt>
            <dd><code class="break-words">.cursor-plugin/marketplace.json</code><br />{dgettext("admin", "Clone the repository and find the plugin’s source directory in .cursor-plugin/marketplace.json. Copy that directory into ~/.cursor/plugins/local/ and reload Cursor. For a team marketplace, mirror the repository to a supported Git host and choose Import from Repo.")}</dd>
          </div>
          <div>
            <dt class="font-semibold">Grok Build</dt>
            <dd><code class="break-words">.grok-plugin/marketplace.json</code><br /><code class="break-words">grok plugin marketplace add &lt;git-url&gt;</code><br /><code class="break-words">grok plugin install &lt;plugin-name&gt; --trust</code></dd>
          </div>
          <div>
            <dt class="font-semibold">agy</dt>
            <dd>
              <code class="break-words">.agy-plugin/marketplace.json</code><br />
              {dgettext(
                "admin",
                "Clone the repository and find the plugin’s source directory in .agy-plugin/marketplace.json (each plugin manifest is .antigravity-plugin/plugin.json). Install it from that local directory; to update later, fetch and reset to origin/main before running install again."
              )}<br />
              <code class="break-words">git clone --depth 1 &lt;git-url&gt; ~/.cache/backplane-marketplace</code><br />
              <code class="break-words">agy plugin install ~/.cache/backplane-marketplace/&lt;plugin-source-dir&gt;</code>
            </dd>
          </div>
          <div>
            <dt class="font-semibold">Sigma</dt>
            <dd><code class="break-words">.sigma-plugin/marketplace.json</code></dd>
          </div>
          <div>
            <dt class="font-semibold">Synapsis</dt>
            <dd><code class="break-words">.synapsis-plugin/marketplace.json</code></dd>
          </div>
        </dl>
      </:body>
    </.dm_modal>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="w-full min-w-0 space-y-6">
      <header class="flex flex-wrap items-start justify-between gap-4">
        <div class="min-w-0">
          <div class={["flex gap-3", if(@selected, do: "items-center", else: "flex-wrap items-baseline")]}>
            <.dm_tooltip :if={@selected} :let={attrs} content={dgettext("admin", "Back to catalog")} position="bottom">
              <.dm_btn {attrs} id="back-to-catalog" navigate={~p"/plugins"} shape="circle" variant="ghost" size="sm" aria-label={dgettext("admin", "Back to catalog")}>
                <.dm_icon name="ui:arrow-left" class="h-5 w-5" />
              </.dm_btn>
            </.dm_tooltip>
            <h1 class="min-w-0 break-words text-3xl font-bold">{if @selected, do: @detail_name, else: page_title(@live_action)}</h1>
            <span :if={@live_action == :index} class="text-sm text-on-surface-variant">{dgettext("admin", "%{count} plugins", count: length(@plugins))}</span>
          </div>
          <p :if={!@selected and @live_action not in [:index, :marketplace]} class="text-sm text-on-surface-variant">{page_description(@live_action)}</p>
          <p :if={@selected && @description} class="mt-1 break-words text-sm text-on-surface-variant">{@description}</p>
        </div>
        <div :if={@live_action == :index} id="catalog-selection-actions" class="ml-auto flex shrink-0 items-center gap-2">
          <.dm_tooltip
            :for={{id, enabled, icon, label} <- [
              {"catalog-enable", "true", "ui:enable", dgettext("admin", "Enable selected plugins")},
              {"catalog-disable", "false", "ui:disable", dgettext("admin", "Disable selected plugins")}
            ]}
            :let={attrs}
            id={id}
            content={label}
            position="bottom"
          >
            <.dm_btn {attrs} id={id} type="button" size="sm" shape="circle" variant="outline"
              aria-label={label} disabled={MapSet.size(@catalog_selection) == 0}
              phx-click="catalog-enable" phx-value-enabled={enabled}>
              <.dm_icon name={icon} class="size-4" />
            </.dm_btn>
          </.dm_tooltip>
        </div>
        <.dm_btn :if={@live_action == :craft} variant="outline" navigate={~p"/plugins/marketplace/backplane/edit"}>{dgettext("admin", "Review marketplace")}</.dm_btn>
        <.dm_btn :if={@live_action == :upstreams} variant="outline" navigate={~p"/plugins/upstreams/history"}>{dgettext("admin", "Sources and sync history")}</.dm_btn>
        <.dm_btn :if={@selected} variant="outline" navigate={~p"/plugins/installations?#{[plugin_id: @selected.id]}"}>{dgettext("admin", "Managed installations")}</.dm_btn>
        <.dm_btn :if={@live_action == :craft} id="add-plugin" type="button" variant="primary" navigate={~p"/plugins/craft/new"}>{dgettext("common", "Add")}</.dm_btn>
        <.dm_btn :if={@live_action == :upstreams} id="add-plugin-source" type="button" variant="primary" phx-click={JS.push("add-source") |> JS.push_focus()}>{dgettext("admin", "Add upstream")}</.dm_btn>
        <div :if={@live_action == :marketplace} class="flex flex-wrap items-center gap-2">
          <.dm_btn id="connect-marketplace" type="button" variant="outline" aria-haspopup="dialog" phx-click={JS.push("connect-marketplace") |> JS.push_focus()}>{dgettext("admin", "Connect a client")}</.dm_btn>
          <.dm_btn id="configure-marketplace" type="button" variant="primary" navigate={~p"/plugins/marketplace/backplane/edit"}>{dgettext("admin", "Configure marketplace")}</.dm_btn>
        </div>
      </header>
      <div :if={@live_action == :index} class="space-y-4">
        <p :if={@plugins == []}>{dgettext("admin", "No plugins yet.")}</p>
        <div :if={@plugins != []} class="overflow-x-auto">
          <.admin_data_grid id="plugin-catalog" data={@list_page.rows} class="[&>thead]:table-header-group!" compact hover server_page
            keyword_field="q" filter_event="catalog-filter" filter_values={@list_filters}>
            <:col :let={plugin} label={dgettext("admin", "Plugin")} header={catalog_header(assigns)}>
              <div class="flex items-center gap-2">
                <input type="checkbox" class="checkbox checkbox-sm shrink-0" id={"catalog-select-#{plugin.id}"} data-grid-row-id={plugin.id} aria-label={dgettext("admin", "Select %{name}", name: @plugin_labels[plugin.id])} checked={MapSet.member?(@catalog_selection, plugin.id)} phx-click="catalog-selection" phx-value-id={plugin.id} />
                <.dm_link navigate={~p"/plugins/#{plugin.id}"} class="break-words font-medium">{plugin.name}</.dm_link>
              </div>
            </:col>
            <:col :let={plugin} label={dgettext("admin", "Source")} filter_field="source"
              filter_options={@plugins |> Enum.map(&catalog_source(&1, @source_names)) |> Enum.uniq() |> Enum.sort() |> enum_options()}>
              <span class="inline-flex items-center gap-2 text-on-surface-variant"><.dm_icon name={if Craft.local?(plugin), do: "ui:wrench", else: "ui:git-branch"} class="h-4 w-4 shrink-0" />
                {catalog_source(plugin, @source_names)}
              </span>
            </:col>
            <:col :let={plugin} label={dgettext("admin", "Status")} filter_field="status"
              filter_options={enum_options(:enabled)}>
              <.dm_badge soft size="sm" variant={if plugin.enabled, do: "success", else: "neutral"}>{catalog_status(plugin.enabled)}</.dm_badge></:col>
          </.admin_data_grid>
        </div>
        <p :if={@plugins != [] and @list_page.rows == []} class="text-on-surface-variant">{dgettext("admin", "No plugins match the current filters.")}</p>
        <.pagination id="catalog-pagination" selected_count={MapSet.size(@catalog_selection)} outside_page_count={catalog_hidden_count(assigns)} event="table-page" page={@list_page.page} page_size={@list_page.page_size} total={@list_page.total} />
      </div>

      <div :if={@live_action == :craft} class="overflow-x-auto">
        <p :if={@list_page.rows == []}>{dgettext("admin", "No local plugins yet.")}</p>
        <.admin_data_grid :if={@list_page.rows != []} id="craft-plugins" data={@list_page.rows} hover zebra pagination={false}>
          <:col :let={plugin} label={dgettext("admin", "Plugin")}><.dm_link navigate={~p"/plugins/#{plugin.id}"}>{plugin.name}</.dm_link></:col>
          <:col :let={plugin} label={dgettext("admin", "Publisher")}>{plugin.publisher}</:col>
          <:col :let={plugin} label={dgettext("common", "Actions")}>
            <.dm_tooltip :let={attrs} content={dgettext("admin", "New version")} position="bottom"><.dm_btn {attrs} id={"craft-version-#{plugin.id}"} aria-label={dgettext("admin", "Create new version of %{name}", name: plugin.name)} type="button" shape="circle" size="xs" variant="outline" navigate={~p"/plugins/craft/#{plugin.id}/versions/new"}><.dm_icon name="ui:git-branch" class="h-4 w-4" /></.dm_btn></.dm_tooltip>
          </:col>
        </.admin_data_grid>
        <.pagination id="craft-pagination" event="table-page" page={@list_page.page} page_size={@list_page.page_size} total={@list_page.total} />
      </div>

      <section :if={@marketplace} id="published-plugins" aria-label={dgettext("admin", "Published plugins")} class="space-y-4">
        <p :if={@published == []} class="text-sm text-on-surface-variant">{dgettext("admin", "No plugins published in this marketplace.")}</p>
        <div :if={@published != []} class="overflow-x-auto">
          <.admin_data_grid id="published-plugins-table" data={@list_page.rows} hover zebra pagination={false} filter_event="table-filter" filter_values={@list_filters}>
            <:col :let={release} label={dgettext("admin", "Plugin")}><.dm_link navigate={~p"/plugins/#{release.plugin_id}?#{[release_id: release.release_id]}"}>{release.name}</.dm_link></:col>
            <:col :let={release} label={dgettext("admin", "Version")}>{release.upstream_version || dgettext("admin", "Unversioned")}</:col>
            <:col :let={release} label={dgettext("admin", "Source")} filter_field="source"
              filter_options={@published |> Enum.map(& &1.source_name) |> Enum.uniq() |> Enum.sort() |> enum_options()}>{release.source_name}</:col>
          </.admin_data_grid>
        </div>
        <.pagination :if={@list_page.total > Enum.min(page_sizes())} id="published-plugins-pagination" event="table-page" page={@list_page.page} page_size={@list_page.page_size} total={@list_page.total} />
      </section>
      <.marketplace_access :if={@modal == :marketplace_access} slug={@marketplace.slug} />

      <section :if={@live_action == :show} id="plugin-contents" aria-labelledby="plugin-contents-heading" class="min-w-0 space-y-4">
        <h2 id="plugin-contents-heading" class="text-xl font-semibold">{dgettext("admin", "Contents")}</h2>
        <%= case @contents do %>
          <% :no_release -> %>
            <p class="text-sm text-on-surface-variant">{dgettext("admin", "No package has been imported yet.")}</p>
          <% :error -> %>
            <p class="text-sm text-error">{dgettext("errors", "Could not read the plugin package.")}</p>
          <% {:ok, []} -> %>
            <p class="text-sm text-on-surface-variant">{dgettext("admin", "No plugin components found.")}</p>
          <% {:ok, groups} -> %>
            <section :for={{label, entries} <- groups} class="min-w-0 rounded-lg border border-outline-variant p-4">
              <h3 class="mb-2 flex items-baseline gap-2 font-semibold">
                {label} <span class="text-sm font-normal text-on-surface-variant">{length(entries)}</span>
              </h3>
              <ul class="grid gap-x-6 gap-y-1 sm:grid-cols-2">
                <li :for={entry <- entries} class="min-w-0 break-words text-sm">
                  <details :if={entry.detail}>
                    <summary class="cursor-pointer py-1 font-medium"><.content_name entry={entry} /></summary>
                    <code :if={entry[:transport]} class="block break-all whitespace-pre-wrap pb-2 text-xs text-on-surface-variant">{entry.detail}</code>
                    <p :if={!entry[:transport]} class="pb-2 text-on-surface-variant">{entry.detail}</p>
                  </details>
                  <span :if={!entry.detail} class="block py-1 font-medium"><.content_name entry={entry} /></span>
                </li>
              </ul>
            </section>
        <% end %>
      </section>

      <Backplane.Admin.Components.PluginBuilds.composition :if={@live_action == :show} builds={@builds} />
      <section :if={@live_action == :show} id="plugin-metadata" aria-labelledby="plugin-metadata-heading" class="min-w-0 space-y-2">
        <h2 id="plugin-metadata-heading" class="text-lg font-semibold">{dgettext("admin", "Metadata")}</h2>
        <dl class="grid gap-x-6 gap-y-2 text-sm sm:grid-cols-2">
          <div :for={{label, value} <- @metadata} class="min-w-0">
            <dt class="text-on-surface-variant">{label}</dt>
            <dd class="break-words">{value}</dd>
          </div>
        </dl>
      </section>

      <div :if={@live_action == :upstreams} class="space-y-4">
        <div class="overflow-x-auto">
          <.admin_data_grid id="plugin-sources" data={@list_page.rows} class="!w-max min-w-full" compact hover zebra pagination={false} filter_event="table-filter" filter_values={@list_filters}>
            <:col :let={row} label={dgettext("admin", "Source")} class="whitespace-nowrap">
              <span class="font-medium">{row.name}</span>
            </:col>
            <:col :let={row} label={dgettext("common", "Type")} filter_field="builtin"
              filter_options={enum_options([{true, dgettext("admin", "Built-in")}, {false, dgettext("admin", "Custom")}])}>
              <.dm_badge data-grid-value={to_string(row.builtin)} variant="neutral" size="sm" soft>
                {if row.builtin, do: dgettext("admin", "Built-in"), else: dgettext("admin", "Custom")}
              </.dm_badge>
            </:col>
            <:col :let={row} label={dgettext("admin", "Description")} class="min-w-56 max-w-xs">
              {upstream_text(row.description)}
            </:col>
            <:col :let={row} label={dgettext("admin", "Repository")} class="min-w-64 max-w-sm font-mono text-xs break-all">
              {row.url}
            </:col>
            <:col :let={row} label={dgettext("admin", "Ref")} class="whitespace-nowrap font-mono text-xs">
              {upstream_text(row.ref)}
            </:col>
            <:col :let={row} label={dgettext("admin", "Path")} class="min-w-56 max-w-xs font-mono text-xs break-all">
              {upstream_text(row.path)}
            </:col>
            <:col :let={row} label={dgettext("admin", "Status")} class="whitespace-nowrap" filter_field="status" filter_options={enum_options(:enabled)}>
              <.dm_badge soft size="sm" variant={if row.enabled, do: "success", else: "neutral"}>{if row.enabled, do: dgettext("common", "Enabled"), else: dgettext("common", "Disabled")}</.dm_badge>
            </:col>
            <:col :let={row} label={dgettext("admin", "Sync")} class="whitespace-nowrap" filter_field="sync" filter_options={sync_options(@sources)}>
              <% {sync_variant, sync_label} = PluginDiagnostics.sync_status_badge(row.status, row.persisted) %>
              <.dm_badge variant={sync_variant} soft size="sm">{sync_label}</.dm_badge>
            </:col>
            <:col :let={row} label={dgettext("admin", "Priority")} class="whitespace-nowrap">
              {if row.persisted, do: row.priority, else: "—"}
            </:col>
            <:col :let={row} label={dgettext("admin", "Schedule")} class="whitespace-nowrap">
              {if row.persisted, do: upstream_schedule(row), else: "—"}
            </:col>
            <:col :let={row} label={dgettext("admin", "Last success")} class="whitespace-nowrap">
              <%= cond do %>
                <% not row.persisted -> %>
                  <span class="text-on-surface-variant">—</span>
                <% row.last_success_at -> %>
                  <.local_time id={"upstream-last-success-#{row.key}"} datetime={row.last_success_at} />
                <% true -> %>
                  <span class="text-on-surface-variant">{dgettext("common", "Never")}</span>
              <% end %>
            </:col>
            <:col :let={row} label={dgettext("admin", "Diagnostics")} class="whitespace-nowrap">
              <.dm_tooltip
                :if={row.diagnostics != []}
                :let={attrs}
                content={dgettext("admin", "Inspect diagnostics")}
                position="bottom"
              >
                <.dm_btn
                  {attrs}
                  id={"diagnostics-source-#{row.key}"}
                  type="button"
                  size="xs"
                  variant="outline"
                  aria-haspopup="dialog"
                  aria-label={dngettext("admin", "Inspect %{count} diagnostic for %{name}", "Inspect %{count} diagnostics for %{name}", length(row.diagnostics), count: length(row.diagnostics), name: row.name)}
                  phx-click={JS.push("inspect-diagnostics", value: %{id: row.source_id}) |> JS.push_focus()}
                >
                  <.dm_icon name="ui:error-circle" class={["h-4 w-4 shrink-0", diagnostic_icon_class(row.status)]} />
                  <span>{dngettext("admin", "%{count} issue", "%{count} issues", length(row.diagnostics), count: length(row.diagnostics))}</span>
                </.dm_btn>
              </.dm_tooltip>
              <span :if={row.diagnostics == []} class="text-on-surface-variant">—</span>
            </:col>
            <:col :let={row} label={dgettext("common", "Actions")} class="whitespace-nowrap">
              <div id={"plugin-source-#{row.key}"} class="flex gap-2">
                <.dm_tooltip :if={row.persisted} :let={attrs} content={dgettext("common", "Edit")} position="bottom">
                  <.dm_btn {attrs} id={"edit-source-#{row.source_id}"} type="button" size="xs" shape="circle" variant="outline" aria-label={"Edit #{row.name} source"} phx-click={JS.push("edit-source", value: %{id: row.source_id}) |> JS.push_focus()}><.dm_icon name="ui:edit" class="h-4 w-4" /></.dm_btn>
                </.dm_tooltip>
                <.dm_btn :if={row.persisted} type="button" size="xs" variant="outline" id={"pause-source-#{row.source_id}"} phx-click="pause-source" phx-value-id={row.source_id} phx-value-paused={to_string(!row.sync_paused)}>
                  {if row.sync_paused, do: dgettext("admin", "Resume sync"), else: dgettext("admin", "Pause sync")}
                </.dm_btn>
                <.dm_tooltip :let={attrs} content={if row.enabled, do: dgettext("common", "Disable"), else: dgettext("common", "Enable")} position="bottom">
                  <.dm_btn {attrs} id={if row.persisted, do: "toggle-source-#{row.source_id}", else: "toggle-preset-#{row.preset_id}"} type="button" size="xs" shape="circle" variant="outline" aria-label={"#{if row.enabled, do: "Disable", else: "Enable"} #{row.name} source"} phx-click={if row.persisted, do: "toggle-source", else: "toggle-preset"} phx-value-id={row.source_id || row.preset_id}><.dm_icon name={if row.enabled, do: "ui:disable", else: "ui:enable"} class="h-4 w-4" /></.dm_btn>
                </.dm_tooltip>
                <.dm_tooltip :let={attrs} content={dgettext("admin", "Sync now")} position="bottom">
                  <.dm_btn {attrs} id={if row.persisted, do: "sync-source-#{row.source_id}", else: "sync-preset-#{row.preset_id}"} type="button" size="xs" shape="circle" variant="outline" aria-label={"Sync #{row.name} source"} phx-click={if row.persisted, do: "sync-source", else: "sync-preset"} phx-value-id={row.source_id || row.preset_id} disabled={row.persisted and (not row.enabled or row.sync_paused or row.source_id in @busy)}><.dm_icon name="ui:sync" class={["h-4 w-4", row.persisted and row.source_id in @busy && "motion-safe:animate-spin"]} /></.dm_btn>
                </.dm_tooltip>
                <.dm_tooltip :if={row.persisted and not row.builtin} :let={attrs} content={dgettext("common", "Delete")} position="bottom">
                  <.dm_btn {attrs} id={"delete-source-#{row.source_id}"} type="button" size="xs" shape="circle" variant="error" aria-label={"Delete #{row.name} source"} phx-click="delete-source" phx-value-id={row.source_id}><.dm_icon name="ui:trash" class="h-4 w-4" /></.dm_btn>
                </.dm_tooltip>
              </div>
            </:col>
          </.admin_data_grid>
        </div>
        <.pagination id="sources-pagination" event="table-page" page={@list_page.page} page_size={@list_page.page_size} total={@list_page.total} />
      </div>

      <.dm_modal :if={@modal == :impact} id="availability-impact" size="lg" phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()}>
        <:title>{impact_title(@preview.action)}</:title>
        <:body>
        <p :if={match?({:delete_source, _}, @preview.action)} class="mb-3 text-error">
          {dgettext("admin", "Deletion is permanent. Choose Delete and revoke to request that managed targets disable their copies on reconnect. External copies and running sessions may remain.")}
        </p>
        <Backplane.Admin.MarketplacePreview.impact preview={@preview} />
        </:body>
        <:footer>
          <.dm_btn type="button" variant="ghost" phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
          <.dm_btn id="confirm-impact" type="button" variant="primary" phx-click="confirm-impact" phx-disable-with={dgettext("admin", "Saving...")}>
            {if match?({:delete_source, _}, @preview.action), do: dgettext("admin", "Delete only"), else: dgettext("common", "Confirm")}
          </.dm_btn>
          <.dm_btn :if={match?({:delete_source, _}, @preview.action) and @preview.assignments != []} id="confirm-and-revoke" type="button" variant="error" phx-click="confirm-impact" phx-value-revoke="true" phx-disable-with={dgettext("admin", "Saving...")}>
            {dgettext("admin", "Delete and revoke")}
          </.dm_btn>
        </:footer>
      </.dm_modal>
      <.source_diagnostics_modal :if={@modal == :diagnostics and @diagnostics_source} source={@diagnostics_source} />

      <.dm_modal :if={@modal == :source} id="plugin-modal" size="xl" phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()}>
        <:title>{source_title(@editing_source)}</:title>
        <:body>
          <p :if={@form_error} id="plugin-form-error" role="alert" class="mb-4 text-sm text-error">{@form_error}</p>
          <.form for={@source_form} id="plugin-source-form" phx-submit="save-source" phx-change="change-source" class="space-y-4">
            <.dm_input field={@source_form[:name]} label={dgettext("common", "Name")} required autofocus />
            <.dm_input field={@source_form[:url]} label={dgettext("admin", "Git repository URL")} helper={dgettext("admin", "HTTPS URL for GitHub, GitLab, Gitea, or another Git host. For a private repository, choose a vault API key and set its git_username when the host does not expect x-access-token.")} required />
            <.outbound_proxy_select field={@source_form[:outbound_proxy_id]} />
            <.dm_input field={@source_form[:ref]} label={dgettext("admin", "Branch, tag or commit")} value={@source_form[:ref].value || "HEAD"} required />
            <.dm_input field={@source_form[:path]} label={dgettext("admin", "Marketplace manifest path (optional)")} helper={dgettext("admin", "Leave empty to discover the marketplace manifest. For a plugin repository, enter its plugin directory.")} />
            <.dm_select field={@source_form[:kind]} label={dgettext("admin", "Source type")} value={@source_form[:kind].value || "marketplace"} options={[{"marketplace", dgettext("admin", "Plugin marketplace")}, {"plugin", dgettext("admin", "Single plugin repository / subdirectory")}]} />
            <.dm_select field={@source_form[:credential_name]} label={dgettext("admin", "Vault credential (optional)")} prompt={dgettext("admin", "Public repository")} options={@credentials} />
            <.dm_input field={@source_form[:repository_credentials]} label={dgettext("admin", "Repository credentials (JSON)")} helper={dgettext("admin", "Map exact HTTPS repository URLs to Vault credential names. Leave empty for anonymous child repositories. Never enter tokens.")} />
            <.dm_input field={@source_form[:priority]} type="number" label={dgettext("admin", "Source priority")} helper={dgettext("admin", "Lower numbers win when selected plugins share a name. Local plugins have priority 100 and win ties.")} value={@source_form[:priority].value || 100} min="0" required />
            <.dm_input field={@source_form[:interval_seconds]} type="number" label={dgettext("admin", "Sync interval (seconds, minimum 1 hour)")} value={@source_form[:interval_seconds].value || 3600} min="3600" />
            <.dm_checkbox field={@source_form[:auto_publish]} label={dgettext("admin", "Automatically publish valid synchronized candidates to the global channel")} checked={@source_form[:auto_publish].value in [true, "true"]} />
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
