defmodule Backplane.Admin.PluginsLive do
  @moduledoc "Plugin candidates, immutable releases, sources and consumer distribution."
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.OutboundProxySelect
  import Backplane.Admin.Components.Pagination
  alias Backplane.Admin.PluginContents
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
       form_error: nil,
       marketplace: nil,
       catalog_selection: MapSet.new(),
       catalog_filters: %{"q" => ""},
       list_page: PluginTablePage.page([]),
       source_form: to_form(%{}, as: :source),
       editing_source: nil,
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
       catalog_selection: MapSet.new(),
       catalog_filters: %{"q" => ""},
       list_page: PluginTablePage.page([])
     )
     |> reload()}
  end

  @impl true
  def handle_event("table-page", %{"refresh" => "true"}, socket), do: {:noreply, reload(socket)}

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
    with [_ | _] = ids <- MapSet.to_list(socket.assigns.catalog_selection),
         {:ok, count} <- Plugins.set_enabled(ids, value == "true") do
      {:noreply,
       socket
       |> assign(catalog_selection: MapSet.new())
       |> reload()
       |> put_flash(:info, dgettext("admin", "%{count} plugins updated", count: count))}
    else
      [] ->
        {:noreply, socket}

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
         {:ok, source} <- Presets.open_source(preset, %{enabled: false}),
         {:ok, source} <- disable_preset_source(source) do
      finish(socket, {:ok, source}, dgettext("admin", "Source and its plugins disabled"))
    else
      _ ->
        {:noreply,
         put_flash(socket, :error, dgettext("errors", "Marketplace could not be added"))}
    end
  end

  def handle_event("cancel", _, socket),
    do: {:noreply, reset_modal(socket)}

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
          finish(
            socket,
            Plugins.delete_source(source),
            dgettext("admin", "Source and its plugins removed")
          )
        end
    end
  end

  def handle_event("sync-source", %{"id" => id}, socket), do: start_sync(socket, id)

  defp disable_preset_source(%{enabled: true} = source),
    do: Plugins.update_source(source, %{enabled: false})

  defp disable_preset_source(source), do: {:ok, source}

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

  defp upstream_schedule(%{enabled: false}),
    do: dgettext("admin", "Source and plugins disabled")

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
      form_error: nil,
      editing_source: nil,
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

    assign(socket,
      plugins: plugins,
      plugin_labels: plugin_labels,
      source_names: source_names,
      sources: sources,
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
        :marketplace -> socket.assigns.published
        :upstreams -> upstream_rows(socket.assigns.sources)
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
                <.dm_mdi name="content-copy" class="size-4" />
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
            <dd><code class="break-words">.agy-plugin/marketplace.json</code><br />{dgettext("admin", "Each plugin manifest is .antigravity-plugin/plugin.json.")}</dd>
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
                <.dm_mdi name="arrow-left" class="h-5 w-5" />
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
              {"catalog-enable", "true", "play", dgettext("admin", "Enable selected plugins")},
              {"catalog-disable", "false", "pause", dgettext("admin", "Disable selected plugins")}
            ]}
            :let={attrs}
            id={id}
            content={label}
            position="bottom"
          >
            <.dm_btn {attrs} id={id} type="button" size="sm" shape="circle" variant="outline"
              aria-label={label} disabled={MapSet.size(@catalog_selection) == 0}
              phx-click="catalog-enable" phx-value-enabled={enabled}>
              <.dm_mdi name={icon} class="size-4" aria-hidden="true" />
            </.dm_btn>
          </.dm_tooltip>
        </div>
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
        <.pagination id="catalog-pagination" selected_count={MapSet.size(@catalog_selection)} outside_page_count={catalog_hidden_count(assigns)} event="table-page" page={@list_page.page} page_size={@list_page.page_size} total={@list_page.total} />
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

      <section :if={@marketplace} id="published-plugins" aria-label={dgettext("admin", "Published plugins")} class="space-y-4">
        <p :if={@published == []} class="text-sm text-on-surface-variant">{dgettext("admin", "No plugins published in this marketplace.")}</p>
        <div :if={@published != []} class="overflow-x-auto">
          <.admin_data_grid id="published-plugins-table" data={@list_page.rows} hover zebra pagination={false}>
            <:col :let={release} label={dgettext("admin", "Plugin")}><.dm_link navigate={~p"/plugins/#{release.plugin_id}?#{[release_id: release.release_id]}"}>{release.name}</.dm_link></:col>
            <:col :let={release} label={dgettext("admin", "Version")}>{release.upstream_version || dgettext("admin", "Unversioned")}</:col>
            <:col :let={release} label={dgettext("admin", "Source")}>{release.source_name}</:col>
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
          <.admin_data_grid id="plugin-sources" data={@list_page.rows} class="!w-max min-w-full" compact hover zebra pagination={false}>
            <:col :let={row} label={dgettext("admin", "Source")} class="whitespace-nowrap">
              <div class="flex items-center gap-2">
                <span class="font-medium">{row.name}</span>
                <.dm_badge :if={row.builtin} variant="neutral">{dgettext("admin", "Built-in")}</.dm_badge>
              </div>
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
            <:col :let={row} label={dgettext("admin", "Status")} class="whitespace-nowrap">
              <.dm_badge variant={if row.enabled, do: "success", else: "neutral"}>{if row.enabled, do: dgettext("common", "Enabled"), else: dgettext("common", "Disabled")}</.dm_badge>
            </:col>
            <:col :let={row} label={dgettext("admin", "Sync")} class="whitespace-nowrap">
              {if row.persisted, do: row.status, else: dgettext("admin", "Not synchronized yet")}
            </:col>
            <:col :let={row} label={dgettext("admin", "Priority")} class="whitespace-nowrap">
              {if row.persisted, do: row.priority, else: "—"}
            </:col>
            <:col :let={row} label={dgettext("admin", "Schedule")} class="whitespace-nowrap">
              {if row.persisted, do: upstream_schedule(row), else: "—"}
            </:col>
            <:col :let={row} label={dgettext("admin", "Last success")} class="whitespace-nowrap">
              {if row.persisted, do: row.last_success_at || dgettext("common", "Never"), else: "—"}
            </:col>
            <:col :let={row} label={dgettext("admin", "Diagnostics")} class="max-w-sm">
              <pre :if={row.diagnostics != []} class="whitespace-pre-wrap break-all font-mono text-xs">{Formata.JSON.encode!(row.diagnostics, pretty: true)}</pre>
              <span :if={row.diagnostics == []}>—</span>
            </:col>
            <:col :let={row} label={dgettext("common", "Actions")} class="whitespace-nowrap">
              <div id={"plugin-source-#{row.key}"} class="flex gap-2">
                <.dm_tooltip :if={row.persisted} :let={attrs} content={dgettext("common", "Edit")} position="bottom">
                  <.dm_btn {attrs} id={"edit-source-#{row.source_id}"} type="button" size="xs" shape="circle" variant="outline" aria-label={"Edit #{row.name} source"} phx-click={JS.push("edit-source", value: %{id: row.source_id}) |> JS.push_focus()}><.dm_mdi name="pencil" class="h-4 w-4" /></.dm_btn>
                </.dm_tooltip>
                <.dm_tooltip :let={attrs} content={if row.enabled, do: dgettext("common", "Disable"), else: dgettext("common", "Enable")} position="bottom">
                  <.dm_btn {attrs} id={if row.persisted, do: "toggle-source-#{row.source_id}", else: "toggle-preset-#{row.preset_id}"} type="button" size="xs" shape="circle" variant="outline" aria-label={"#{if row.enabled, do: "Disable", else: "Enable"} #{row.name} source"} phx-click={if row.persisted, do: "toggle-source", else: "toggle-preset"} phx-value-id={row.source_id || row.preset_id}><.dm_mdi name={if row.enabled, do: "pause", else: "play"} class="h-4 w-4" /></.dm_btn>
                </.dm_tooltip>
                <.dm_tooltip :let={attrs} content={dgettext("admin", "Sync now")} position="bottom">
                  <.dm_btn {attrs} id={if row.persisted, do: "sync-source-#{row.source_id}", else: "sync-preset-#{row.preset_id}"} type="button" size="xs" shape="circle" variant="outline" aria-label={"Sync #{row.name} source"} phx-click={if row.persisted, do: "sync-source", else: "sync-preset"} phx-value-id={row.source_id || row.preset_id} disabled={row.persisted and (not row.enabled or row.source_id in @busy)}><.dm_mdi name="sync" class={["h-4 w-4", row.persisted and row.source_id in @busy && "motion-safe:animate-spin"]} /></.dm_btn>
                </.dm_tooltip>
                <.dm_tooltip :if={row.persisted and not row.builtin} :let={attrs} content={dgettext("common", "Delete")} position="bottom">
                  <.dm_btn {attrs} id={"delete-source-#{row.source_id}"} type="button" size="xs" shape="circle" variant="error" aria-label={"Delete #{row.name} source"} phx-click="delete-source" phx-value-id={row.source_id} confirm={"Delete #{row.name}, its plugins and all their versions?"}><.dm_mdi name="delete" class="h-4 w-4" /></.dm_btn>
                </.dm_tooltip>
              </div>
            </:col>
          </.admin_data_grid>
        </div>
        <.pagination id="sources-pagination" event="table-page" page={@list_page.page} page_size={@list_page.page_size} total={@list_page.total} />
      </div>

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
            <.dm_input field={@source_form[:priority]} type="number" label={dgettext("admin", "Source priority")} helper={dgettext("admin", "Lower numbers win when selected plugins share a name. Local plugins have priority 100 and win ties.")} value={@source_form[:priority].value || 100} min="0" required />
            <.dm_input field={@source_form[:interval_seconds]} type="number" label={dgettext("admin", "Sync interval (seconds, minimum 1 hour)")} value={@source_form[:interval_seconds].value || 3600} min="3600" />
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
