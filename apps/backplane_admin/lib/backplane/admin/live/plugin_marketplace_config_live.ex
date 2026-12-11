defmodule Backplane.Admin.PluginMarketplaceConfigLive do
  @moduledoc "Select local plugin versions for one Backplane marketplace."
  use Backplane.Admin, :live_view
  import Backplane.Admin.Components.Pagination, only: [pagination: 1]

  alias Backplane.Admin.Components.GridQuery
  alias Backplane.Admin.PluginTablePage
  alias Backplane.Plugins
  alias Backplane.Plugins.Marketplaces

  @impl true
  def handle_params(params, _uri, socket) do
    market = Marketplaces.backplane!()
    choices = Marketplaces.choices()
    pins = MapSet.new(market.release_ids)

    selected =
      for {plugin, releases} <- choices,
          r <- releases,
          MapSet.member?(pins, r.id),
          into: %{},
          do: {plugin.id, r.id}

    fields = %{
      "enabled_plugins" => Map.keys(selected),
      "versions" => Map.merge(default_versions(choices), selected)
    }

    {:noreply,
     assign(socket,
       current_path: "/plugins/marketplace",
       market: market,
       choices: choices,
       source_names: Map.new(Plugins.list_sources(), &{&1.id, &1.name}),
       search: "",
       sources: [],
       form: to_form(fields, as: :marketplace),
       error: nil
     )
     |> paginate(%{page: params["page"]})}
  end

  @impl true
  def handle_event("marketplace-search", %{"q" => q} = params, socket) when is_binary(q) do
    request = %{socket.assigns.paging | page: 1}

    {:noreply,
     socket
     |> assign(search: q, sources: GridQuery.enum_values(params["source"]))
     |> paginate(request)}
  end

  def handle_event("marketplace-page", %{"refresh" => "true"}, socket) do
    choices = Marketplaces.choices()
    fields = socket.assigns.form.params

    retained =
      for {plugin, releases} <- choices,
          release <- releases,
          release.id == fields["versions"][plugin.id],
          into: %{},
          do: {plugin.id, release.id}

    fields = %{
      "enabled_plugins" => Enum.filter(fields["enabled_plugins"], &Map.has_key?(retained, &1)),
      "versions" => Map.merge(default_versions(choices), retained)
    }

    {:noreply,
     socket
     |> assign(
       choices: choices,
       source_names: Map.new(Plugins.list_sources(), &{&1.id, &1.name}),
       form: to_form(fields, as: :marketplace)
     )
     |> paginate(socket.assigns.paging)}
  end

  def handle_event("marketplace-page", params, socket) do
    request = PluginTablePage.request(socket.assigns.paging, params)
    {:noreply, paginate(socket, request)}
  end

  def handle_event(event, %{"marketplace" => params} = payload, socket)
      when event in ["change-marketplace", "save-marketplace"] do
    with %{"enabled_plugins" => enabled} when is_list(enabled) <- params,
         versions when is_map(versions) <- Map.get(params, "versions", %{}),
         enabled = Enum.reject(enabled, &(&1 == "")),
         page_ids = socket.assigns.page_ids,
         true <- Map.get(params, "visible", socket.assigns.visible) == socket.assigns.visible,
         versions = Map.drop(versions, Enum.map(page_ids, &("_unused_" <> &1))),
         true <- Enum.all?(enabled ++ Map.keys(versions), &(&1 in page_ids)) do
      outside = socket.assigns.form.params["enabled_plugins"] -- page_ids

      checked =
        if payload["_target"] == ["marketplace", "select_all"] and event == "change-marketplace" do
          if params["select_all"] == "true", do: page_ids, else: []
        else
          enabled
        end

      fields = %{
        "enabled_plugins" => outside ++ checked,
        "versions" => Map.merge(socket.assigns.form.params["versions"], versions)
      }

      socket = assign(socket, form: to_form(fields, as: :marketplace), error: nil)
      if event == "save-marketplace", do: save(socket, fields), else: {:noreply, socket}
    else
      _ -> {:noreply, assign(socket, error: selection_error())}
    end
  end

  defp default_versions(choices) do
    for {plugin, [latest | _]} <- choices, into: %{}, do: {plugin.id, latest.id}
  end

  defp paginate(socket, request) do
    query = socket.assigns.search |> String.trim() |> search_text()

    matches =
      Enum.filter(socket.assigns.choices, fn {plugin, releases} ->
        source = source_name(plugin, socket.assigns.source_names)

        (socket.assigns.sources == [] or source in socket.assigns.sources) and
          (query == "" or
             Enum.any?([plugin.name, source | Enum.map(releases, &version_label/1)], fn text ->
               String.contains?(search_text(text), query)
             end))
      end)

    paging = PluginTablePage.page(matches, request)
    ids = for {plugin, [_ | _]} <- paging.rows, do: plugin.id
    assign(socket, paging: paging, page_ids: ids, visible: Enum.join(ids, ","))
  end

  defp search_text(value),
    do: value |> String.normalize(:nfkc) |> String.downcase() |> String.normalize(:nfkc)

  defp source_name(plugin, names), do: Map.get(names, plugin.source_id, plugin.publisher)

  defp source_options(choices, names) do
    choices
    |> Enum.map(fn {plugin, _} -> source_name(plugin, names) end)
    |> Enum.uniq()
    |> Enum.sort()
    |> enum_options()
  end

  defp save(socket, %{"enabled_plugins" => enabled, "versions" => versions}) do
    # Only accept exact versions belonging to a checked plugin in this catalog.
    selected =
      for {plugin, releases} <- socket.assigns.choices,
          plugin.id in enabled,
          release <- releases,
          release.id == versions[plugin.id],
          do: release.id

    editable_ids = for {plugin, [_ | _]} <- socket.assigns.choices, do: plugin.id

    result =
      if length(selected) == length(enabled),
        do: Marketplaces.update_selection(socket.assigns.market, selected, editable_ids),
        else: {:error, :invalid_selection}

    case result do
      {:ok, _} ->
        {:noreply,
         socket
         |> put_flash(:info, dgettext("admin", "Marketplace published"))
         |> push_navigate(to: ~p"/plugins/marketplace")}

      {:error, %Ecto.Changeset{} = changeset} ->
        errors =
          Enum.map_join(changeset.errors, ". ", fn {field, {message, options}} ->
            "#{field} " <> Gettext.dgettext(Backplane.Admin.Gettext, "errors", message, options)
          end)

        {:noreply, assign(socket, error: errors)}

      {:error, :not_found} ->
        {:noreply, assign(socket, error: dgettext("errors", "Marketplace not found"))}

      {:error, _} ->
        {:noreply, assign(socket, error: selection_error())}
    end
  end

  defp selection_error,
    do: dgettext("errors", "Select a valid version for each checked plugin.")

  defp version_label(release) do
    version = release.upstream_version || dgettext("admin", "Unversioned")

    state =
      if release.published_at,
        do: dgettext("admin", "Published"),
        else: dgettext("admin", "Candidate")

    "#{version} · #{String.slice(release.artifact_digest, 0, 12)} · #{state}"
  end

  defp selection_header(assigns) do
    selected = MapSet.new(assigns.form[:enabled_plugins].value)
    visible = MapSet.new(assigns.page_ids)

    state =
      cond do
        MapSet.disjoint?(selected, visible) -> "false"
        MapSet.subset?(visible, selected) -> "true"
        true -> "mixed"
      end

    assigns = assign(assigns, :selection_state, state)

    ~H"""
    <.dm_checkbox id="marketplace-select-all" name="marketplace[select_all]" {%{form: "plugin-marketplace-form"}} value="true" hidden_input={false}
      label={dgettext("admin", "Plugin")} aria-label={dgettext("admin", "Select all plugins with versions on this page")}
      checked={@selection_state == "true"} aria-checked={@selection_state} phx-hook="SkillConfigSelection"
      disabled={@page_ids == []} />
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="w-full min-w-0 space-y-6">
      <header>
        <h1 class="break-words text-3xl font-bold">{dgettext("admin", "Configure %{name} marketplace", name: "backplane")}</h1>
        <p class="text-sm text-on-surface-variant">{dgettext("admin", "Select the plugin versions to publish through this marketplace.")}</p>
      </header>
      <p :if={@choices == []} class="text-sm">{dgettext("admin", "No plugins are available for this marketplace.")} <.dm_link navigate={~p"/plugins"}>{dgettext("admin", "Open catalog")}</.dm_link></p>
      <div :if={@choices != []} class="min-w-0 overflow-x-auto" role="region" aria-label={dgettext("admin", "Marketplace plugins")} tabindex="0">
        <.admin_data_grid id="marketplace-plugins" data={@paging.rows} style="min-width: 45rem" hover zebra server_page
          keyword_field="q" filter_event="marketplace-search" filter_values={%{"q" => @search, "source" => @sources}}>
          <:col :let={{plugin, releases}} label={dgettext("admin", "Plugin")} header={selection_header(assigns)}>
            <.dm_checkbox id={"marketplace-enable-#{plugin.id}"} data-grid-row-id={plugin.id} name="marketplace[enabled_plugins][]" {%{form: "plugin-marketplace-form"}} value={plugin.id} label={plugin.name} label_class="min-w-0 break-all" hidden_input={false} checked={plugin.id in @form[:enabled_plugins].value} disabled={releases == []} />
          </:col>
          <:col :let={{plugin, _}} label={dgettext("admin", "Source")} filter_field="source" filter_options={source_options(@choices, @source_names)}>{source_name(plugin, @source_names)}</:col>
          <:col :let={{plugin, releases}} label={dgettext("admin", "Version")}>
            <.dm_select :if={releases != []} id={"marketplace-release-#{plugin.id}"} name={"marketplace[versions][#{plugin.id}]"} {%{form: "plugin-marketplace-form"}} aria-label={dgettext("admin", "Marketplace version for %{name}", name: plugin.name)} select_class="w-full min-w-0" options={Enum.map(releases, &{&1.id, version_label(&1)})} value={@form[:versions].value[plugin.id]} disabled={plugin.id not in @form[:enabled_plugins].value} />
            <span :if={releases == []} class="text-sm">{dgettext("admin", "No versions available.")} <.dm_link navigate={~p"/plugins/#{plugin.id}"}>{dgettext("admin", "View plugin")}</.dm_link></span>
          </:col>
        </.admin_data_grid>
        <p :if={@paging.total == 0} class="text-sm">{dgettext("admin", "No plugins match the current search.")}</p>
      </div>
      <.pagination id="marketplace-pagination" selected_count={length(@form[:enabled_plugins].value)} page={@paging.page} page_size={@paging.page_size} total={@paging.total} event="marketplace-page" />
      <.form for={@form} id="plugin-marketplace-form" phx-change="change-marketplace" phx-submit="save-marketplace" class="space-y-4">
        <input type="hidden" name="marketplace[enabled_plugins][]" value="" />
        <input type="hidden" name="marketplace[visible]" value={@visible} />
        <div class="sticky bottom-[var(--admin-pagination-height,0px)] z-10 flex flex-wrap items-center gap-2 border-t border-outline-variant bg-surface py-2">
          <p :if={@error} id="plugin-form-error" role="alert" class="w-full text-sm text-error">{@error}</p>
          <span role="status" class="text-sm">{dgettext("admin", "%{count} selected", count: length(@form[:enabled_plugins].value))}. {dgettext("admin", "%{count} outside this page", count: length(@form[:enabled_plugins].value -- @page_ids))}</span>
          <.dm_btn type="submit" variant="primary" phx-disable-with={dgettext("admin", "Publishing…")}>{dgettext("admin", "Publish changes")}</.dm_btn>
          <.dm_btn id="cancel-marketplace" type="button" variant="ghost" navigate={~p"/plugins/marketplace"}>{dgettext("common", "Cancel")}</.dm_btn>
        </div>
      </.form>
    </div>
    """
  end
end
