defmodule Backplane.Admin.PluginMarketplaceConfigLive do
  @moduledoc "Select local plugin versions for one Backplane marketplace."
  use Backplane.Admin, :live_view
  import Backplane.Admin.Components.Pagination, only: [pagination: 1]

  alias Backplane.Admin.Components.GridQuery
  alias Backplane.Admin.PluginTablePage
  alias Backplane.Admin.MarketplacePreview
  alias Backplane.Plugins.Marketplaces

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> assign(current_path: "/plugins/marketplace", search: "", sources: [])
     |> load(%{})
     |> paginate(%{page: params["page"]})}
  end

  defp load(socket, edits) do
    editor = Marketplaces.editor(Marketplaces.backplane!())

    # A deliberate refresh replays only the operator's edits on top of the
    # latest pins. New selections by other operators are never unchecked.
    selected =
      Enum.reduce(edits, editor.selected, fn
        {id, nil}, pins ->
          Map.delete(pins, id)

        {id, release}, pins ->
          if Marketplaces.selection_option(editor, id, release),
            do: Map.put(pins, id, release),
            else: pins
      end)

    fields = %{
      "enabled_plugins" => Map.keys(selected),
      "versions" => Map.merge(Map.new(editor.latest, fn {id, _} -> {id, "latest"} end), selected)
    }

    {:ok, preview} = Marketplaces.preview_selection(editor, selected)
    lost = Enum.any?(edits, fn {id, release} -> selected[id] != release end)

    assign(socket,
      editor: editor,
      choices: editor.choices,
      source_names: editor.source_names,
      form: to_form(fields, as: :marketplace),
      error:
        if(lost,
          do:
            dgettext(
              "admin",
              "Some selections are no longer available. Review the refreshed preview."
            )
        ),
      conflict: nil,
      preview: preview
    )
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
    {:selection, _, delta, _} = socket.assigns.preview.action
    edits = Map.new(delta, &{&1.plugin_id, if(&1.follow_latest, do: "latest", else: &1.to)})
    {:noreply, socket |> load(edits) |> paginate(socket.assigns.paging)}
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

      case update_preview(socket, fields) do
        {:ok, updated} when event == "save-marketplace" -> save(updated)
        {:ok, updated} -> {:noreply, updated}
        {:error, _} -> {:noreply, assign(socket, error: selection_error())}
      end
    else
      _ -> {:noreply, assign(socket, error: selection_error())}
    end
  end

  def handle_event(event, _, socket) when event in ["change-marketplace", "save-marketplace"],
    do: {:noreply, assign(socket, error: selection_error())}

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

  defp update_preview(socket, %{"enabled_plugins" => enabled, "versions" => versions} = fields) do
    selected = Map.take(versions, enabled)

    current = socket.assigns.form.params

    cond do
      map_size(selected) != length(enabled) ->
        {:error, :invalid_selection}

      selected == Map.take(current["versions"], current["enabled_plugins"]) ->
        # Save the reviewed baseline, including assignments, across submits.
        {:ok, assign(socket, form: to_form(fields, as: :marketplace), error: nil)}

      true ->
        with {:ok, preview} <- Marketplaces.preview_selection(socket.assigns.editor, selected) do
          {:ok,
           assign(socket, form: to_form(fields, as: :marketplace), preview: preview, error: nil)}
        end
    end
  end

  defp save(%{assigns: %{conflict: conflict}} = socket) when not is_nil(conflict),
    do: {:noreply, socket}

  defp save(socket) do
    case Marketplaces.apply_change(socket.assigns.preview) do
      {:ok, _market} ->
        MarketplacePreview.record(socket.assigns.preview)

        {:noreply,
         socket
         |> put_flash(:info, dgettext("admin", "Marketplace published"))
         |> push_navigate(to: ~p"/plugins/marketplace")}

      {:error, {:conflict, current}} ->
        {:noreply, assign(socket, conflict: current)}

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

  defp version_options([latest | _] = releases) do
    automatic = dgettext("admin", "Latest (automatic)") <> " · " <> version_label(latest)
    [{"latest", automatic} | Enum.map(releases, &{&1.id, version_label(&1)})]
  end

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
        <p class="text-sm text-on-surface-variant">{dgettext("admin", "Selected plugins follow the latest import, including candidates. Choose a specific version to keep it fixed.")}</p>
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
            <.dm_select :if={releases != []} id={"marketplace-release-#{plugin.id}"} name={"marketplace[versions][#{plugin.id}]"} {%{form: "plugin-marketplace-form"}} aria-label={dgettext("admin", "Marketplace version for %{name}", name: plugin.name)} select_class="w-full min-w-0" options={version_options(releases)} value={@form[:versions].value[plugin.id]} disabled={plugin.id not in @form[:enabled_plugins].value} />
            <span :if={releases == []} class="text-sm">{dgettext("admin", "No versions available.")} <.dm_link navigate={~p"/plugins/#{plugin.id}"}>{dgettext("admin", "View plugin")}</.dm_link></span>
          </:col>
        </.admin_data_grid>
        <p :if={@paging.total == 0} class="text-sm">{dgettext("admin", "No plugins match the current search.")}</p>
      </div>
      <.pagination id="marketplace-pagination" selected_count={length(@form[:enabled_plugins].value)} page={@paging.page} page_size={@paging.page_size} total={@paging.total} event="marketplace-page" />
      <section :if={@conflict} id="marketplace-conflict" role="alert" class="space-y-2 rounded-lg border border-error p-4 text-sm">
        <h2 class="font-semibold">{dgettext("admin", "The marketplace changed while you were editing. Nothing was published.")}</h2>
        <p>{dgettext("admin", "Your edits are still selected. Review current pins and refresh before publishing.")}</p>
        <ul class="max-h-64 overflow-y-auto" tabindex="0">
          <li :for={pin <- @conflict.current} class="break-all">
            {pin.name} · {MarketplacePreview.release_label(pin)} · {dgettext("admin", "Priority %{priority}", priority: pin.priority)}
          </li>
        </ul>
        <p :if={@conflict.current == []}>{dgettext("admin", "There are no current pins.")}</p>
        <.dm_btn type="button" id="marketplace-refresh-preview" phx-click="marketplace-page" phx-value-refresh="true">{dgettext("admin", "Refresh and reapply my edits")}</.dm_btn>
      </section>
      <MarketplacePreview.impact preview={@preview} />
      <.form for={@form} id="plugin-marketplace-form" phx-change="change-marketplace" phx-submit="save-marketplace" class="space-y-4">
        <input type="hidden" name="marketplace[enabled_plugins][]" value="" />
        <input type="hidden" name="marketplace[visible]" value={@visible} />
        <div class="sticky bottom-[var(--admin-pagination-height,0px)] z-10 flex flex-wrap items-center gap-2 border-t border-outline-variant bg-surface py-2">
          <p :if={@error} id="plugin-form-error" role="alert" class="w-full text-sm text-error">{@error}</p>
          <span role="status" class="text-sm">{dgettext("admin", "%{count} selected", count: length(@form[:enabled_plugins].value))}. {dgettext("admin", "%{count} outside this page", count: length(@form[:enabled_plugins].value -- @page_ids))}</span>
          <.dm_btn type="submit" disabled={not is_nil(@conflict)} variant="primary" phx-disable-with={dgettext("admin", "Publishing…")}>{dgettext("admin", "Publish changes")}</.dm_btn>
          <.dm_btn id="cancel-marketplace" type="button" variant="ghost" navigate={~p"/plugins/marketplace"}>{dgettext("common", "Cancel")}</.dm_btn>
        </div>
      </.form>
    </div>
    """
  end
end
