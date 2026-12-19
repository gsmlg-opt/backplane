defmodule Backplane.Admin.SkillUpstreamLive do
  @moduledoc """
  Manage upstream skill sync sources (e.g. GitHub repos).
  - Index: lists sources with [Sync] and [Edit] actions.
  - New: standalone page with creation form.
  - Edit: source settings, sync tags, category, and delete.
  """

  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.OutboundProxySelect

  alias Backplane.Skills.SkillSources
  alias Backplane.Skills.SkillSource

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       current_path: "/skills/upstream",
       loading: true,
       sources: [],
       selected: MapSet.new(),
       category_form: nil,
       form: nil,
       editing_source: nil,
       syncing_id: nil,
       sync_task: nil,
       tag_input: "",
       show_import: false
     )
     |> allow_upload(:import_file,
       accept: ~w(.json),
       max_entries: 1,
       max_file_size: 1_000_000
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    case socket.assigns.live_action do
      :index ->
        {:noreply,
         socket
         |> assign(
           form: nil,
           editing_source: nil,
           current_path: "/skills/upstream"
         )
         |> load_sources()}

      :new ->
        changeset = SkillSource.changeset(%SkillSource{}, %{})

        {:noreply,
         assign(socket,
           form: to_form(changeset, as: :skill_source),
           editing_source: nil,
           tag_input: "",
           current_path: "/skills/upstream"
         )}

      :show ->
        case SkillSources.get(params["id"]) do
          {:ok, source} ->
            {:noreply,
             socket
             |> assign(
               editing_source: source,
               form: nil,
               current_path: "/skills/upstream"
             )
             |> load_sources()}

          {:error, :not_found} ->
            {:noreply,
             socket
             |> put_flash(:error, dgettext("errors", "Source not found"))
             |> push_patch(to: ~p"/skills/upstream")}
        end

      :edit ->
        case SkillSources.get(params["id"]) do
          {:ok, source} ->
            changeset = SkillSource.changeset(source, %{})

            {:noreply,
             assign(socket,
               editing_source: source,
               managed_counts: SkillSources.managed_counts(),
               form: to_form(changeset, as: :skill_source),
               tag_input: Enum.join(source.sync_tags || [], ", "),
               current_path: "/skills/upstream"
             )}

          {:error, :not_found} ->
            {:noreply,
             socket
             |> put_flash(:error, dgettext("errors", "Source not found"))
             |> push_patch(to: ~p"/skills/upstream")}
        end
    end
  end

  # ── Events ──────────────────────────────────────────────────────────────────

  @impl true
  def handle_event("refresh_grid", _params, socket), do: {:noreply, load_sources(socket)}

  def handle_event("save-source", %{"skill_source" => params}, socket) do
    input = Map.get(params, "sync_tags_input", socket.assigns.tag_input)
    socket = assign(socket, :tag_input, input)
    tags = parse_tags(input)
    params = Map.put(params, "sync_tags", tags)

    case SkillSources.create(params) do
      {:ok, source} ->
        Backplane.Admin.Audit.record("skill_source.create", "skill_source", source.id)

        {:noreply,
         socket
         |> put_flash(:info, dgettext("admin", "Source added"))
         |> push_navigate(to: ~p"/skills/upstream")}

      {:error, changeset} ->
        {:noreply, assign(socket, form: to_form(changeset, as: :skill_source))}
    end
  end

  def handle_event("update-source", %{"skill_source" => params}, socket) do
    source = socket.assigns.editing_source

    input = Map.get(params, "sync_tags_input", socket.assigns.tag_input)
    socket = assign(socket, :tag_input, input)
    tags = parse_tags(input)
    attrs = Map.put(params, "sync_tags", tags)

    case SkillSources.update(source, attrs) do
      {:ok, updated} ->
        Backplane.Admin.Audit.record("skill_source.update", "skill_source", updated.id)

        {:noreply,
         socket
         |> put_flash(:info, dgettext("admin", "Source '%{name}' updated", name: updated.name))
         |> push_navigate(to: ~p"/skills/upstream")}

      {:error, changeset} ->
        {:noreply, assign(socket, form: to_form(changeset, as: :skill_source))}
    end
  end

  def handle_event("validate-source", %{"skill_source" => params}, socket) do
    source = socket.assigns.editing_source || %SkillSource{}

    changeset =
      source
      |> SkillSource.changeset(params)
      |> Map.put(:action, :validate)

    {:noreply,
     assign(socket,
       form: to_form(changeset, as: :skill_source),
       tag_input: Map.get(params, "sync_tags_input", socket.assigns.tag_input)
     )}
  end

  def handle_event("delete-source", %{"id" => id}, socket) do
    case SkillSources.get(id) do
      {:ok, source} ->
        case SkillSources.delete(source) do
          {:ok, _} ->
            Backplane.Admin.Audit.record("skill_source.delete", "skill_source", source.id)

            {:noreply,
             socket
             |> put_flash(:info, dgettext("admin", "Source deleted"))
             |> push_navigate(to: ~p"/skills/upstream")}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, dgettext("errors", "Failed to delete source"))}
        end

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Source not found"))}
    end
  end

  def handle_event("toggle-source", %{"id" => id}, socket) do
    if Enum.any?(socket.assigns.sources, &(&1.id == id)) do
      selected = socket.assigns.selected

      selected =
        if MapSet.member?(selected, id),
          do: MapSet.delete(selected, id),
          else: MapSet.put(selected, id)

      {:noreply, assign(socket, selected: selected)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle-all-sources", _params, socket) do
    all = source_ids(socket.assigns.sources)
    selected = if socket.assigns.selected == all, do: MapSet.new(), else: all
    {:noreply, assign(socket, selected: selected)}
  end

  def handle_event("open-bulk-category", _params, socket) do
    if MapSet.size(socket.assigns.selected) > 0,
      do: {:noreply, assign(socket, category_form: to_form(%{"category" => ""}))},
      else: {:noreply, socket}
  end

  def handle_event("cancel", _params, socket) do
    {:noreply, assign(socket, category_form: nil)}
  end

  def handle_event("bulk-set-category", %{"category" => category}, socket) do
    sources = selected_sources(socket)

    updated =
      for source <- sources,
          {:ok, saved} <- [SkillSources.update(source, %{category: category})] do
        Backplane.Admin.Audit.record("skill_source.update", "skill_source", saved.id)
        saved
      end

    {:noreply,
     socket
     |> assign(category_form: nil)
     |> put_bulk_result(
       sources,
       updated,
       dgettext("admin", "Updated category on %{count} source(s)", count: length(updated))
     )
     |> load_sources()}
  end

  def handle_event("bulk-delete-sources", _params, socket) do
    sources = selected_sources(socket)

    deleted =
      for source <- sources, {:ok, removed} <- [SkillSources.delete(source)] do
        Backplane.Admin.Audit.record("skill_source.delete", "skill_source", removed.id)
        removed
      end

    {:noreply,
     socket
     |> assign(selected: MapSet.new())
     |> put_bulk_result(
       sources,
       deleted,
       dgettext("admin", "Deleted %{count} source(s)", count: length(deleted))
     )
     |> load_sources()}
  end

  def handle_event("set-sync", %{"id" => id, "enabled" => value}, socket)
      when value in ["true", "false"] do
    with {:ok, %{source_type: "github"} = source} <- SkillSources.get(id),
         {:ok, _} <- SkillSources.update(source, %{enabled: value == "true"}) do
      Backplane.Admin.Audit.record("skill_source.sync_pause", "skill_source", id)

      message =
        if value == "true",
          do: dgettext("admin", "Sync resumed"),
          else: dgettext("admin", "Sync paused. Published skills remain available.")

      {:noreply, socket |> load_sources() |> put_flash(:info, message)}
    else
      _ ->
        {:noreply,
         put_flash(socket, :error, dgettext("errors", "Source settings could not be updated."))}
    end
  end

  def handle_event("sync-source", %{"id" => id}, socket) do
    {:noreply, start_sync(socket, id)}
  end

  def handle_event("sync-all", _params, socket) do
    {:noreply, start_sync(socket, :all)}
  end

  def handle_event("export-sources", _params, socket) do
    sources = socket.assigns.sources

    export_data =
      Enum.map(sources, fn s ->
        %{
          name: s.name,
          source_type: s.source_type,
          url: s.url,
          branch: s.branch,
          path_prefix: s.path_prefix,
          enabled: s.enabled,
          category: s.category,
          sync_tags: s.sync_tags
        }
      end)

    json = Formata.JSON.encode!(export_data, pretty: true)
    filename = "skill_sources_#{Date.utc_today()}.json"

    {:noreply,
     socket
     |> push_event("download", %{
       content: json,
       filename: filename,
       content_type: "application/json"
     })}
  end

  def handle_event("toggle-import", _params, socket) do
    {:noreply, assign(socket, show_import: !socket.assigns.show_import)}
  end

  def handle_event("import-sources", _params, socket) do
    consumed =
      consume_uploaded_entries(socket, :import_file, fn %{path: path}, _entry ->
        content = File.read!(path)
        {:ok, Formata.JSON.decode!(content)}
      end)

    case consumed do
      [entries] when is_list(entries) ->
        results =
          Enum.map(entries, fn entry ->
            attrs = %{
              "name" => entry["name"],
              "source_type" => entry["source_type"] || "github",
              "url" => entry["url"],
              "branch" => entry["branch"] || "main",
              "path_prefix" => entry["path_prefix"] || "skills/",
              "enabled" => Map.get(entry, "enabled", true),
              "category" => entry["category"],
              "sync_tags" => entry["sync_tags"] || []
            }

            SkillSources.create(attrs)
          end)

        created = Enum.count(results, &match?({:ok, _}, &1))
        if created > 0, do: Backplane.Admin.Audit.record("skill_source.import", "skill_source")
        failed = Enum.count(results, &match?({:error, _}, &1))

        msg =
          if failed > 0,
            do:
              dgettext(
                "admin",
                "Imported %{created} source(s), %{failed} skipped (duplicate or invalid)",
                created: created,
                failed: failed
              ),
            else: dgettext("admin", "Imported %{created} source(s)", created: created)

        {:noreply,
         socket
         |> put_flash(:info, msg)
         |> assign(show_import: false)
         |> load_sources()}

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           dgettext("errors", "Invalid file. Expected a JSON array of sources.")
         )}
    end
  rescue
    e ->
      {:noreply,
       put_flash(
         socket,
         :error,
         dgettext("errors", "Import failed: %{reason}", reason: Exception.message(e))
       )}
  end

  def handle_event("validate-import", _params, socket) do
    {:noreply, socket}
  end

  # ── Info handlers ───────────────────────────────────────────────────────────

  @impl true
  def handle_info({:upstream_sync_progress, pid}, %{assigns: %{sync_task: {pid, _ref}}} = socket) do
    {:noreply, load_sources(socket)}
  end

  def handle_info(
        {:upstream_sync_finished, pid, result},
        %{assigns: %{sync_task: {pid, ref}}} = socket
      ) do
    Process.demonitor(ref, [:flush])
    {kind, message} = sync_flash(socket.assigns.syncing_id, result)

    {:noreply, socket |> put_flash(kind, message) |> clear_sync() |> load_sources()}
  end

  def handle_info(
        {:DOWN, ref, :process, pid, _reason},
        %{assigns: %{sync_task: {pid, ref}}} = socket
      ) do
    {:noreply,
     socket
     |> put_flash(:error, dgettext("errors", "Upstream sync stopped before completion."))
     |> clear_sync()
     |> load_sources()}
  end

  defp start_sync(%{assigns: %{sync_task: {_pid, _ref}}} = socket, _scope), do: socket

  defp start_sync(socket, scope) do
    listener = self()

    case Task.Supervisor.start_child(Backplane.Skills.SyncSupervisor, fn ->
           result = run_sync(scope, listener)
           send(listener, {:upstream_sync_finished, self(), result})
         end) do
      {:ok, pid} ->
        assign(socket, syncing_id: scope, sync_task: {pid, Process.monitor(pid)})

      {:error, :max_children} ->
        put_flash(socket, :error, dgettext("errors", "An upstream sync is already running."))

      {:error, _reason} ->
        put_flash(socket, :error, dgettext("errors", "Could not start upstream sync."))
    end
  end

  defp clear_sync(socket), do: assign(socket, syncing_id: nil, sync_task: nil)

  defp run_sync(:all, listener) do
    results =
      SkillSources.list()
      |> Enum.filter(&(&1.enabled and &1.source_type == "github"))
      |> Enum.map(fn source ->
        result = SkillSources.sync_from_source(source)
        send(listener, {:upstream_sync_progress, self()})
        result
      end)

    if Enum.any?(results, &match?({:ok, _}, &1)),
      do: Backplane.Admin.Audit.record("skill_source.sync_all", "skill_source")

    results
  end

  defp run_sync(id, _listener) do
    with {:ok, source} <- SkillSources.get(id),
         {:ok, _} = result <- SkillSources.sync_from_source(source) do
      Backplane.Admin.Audit.record("skill_source.sync", "skill_source", source.id)
      result
    end
  end

  defp sync_flash(:all, results) do
    total = Enum.sum(for {:ok, result} <- results, do: result.synced)
    errors = Enum.count(results, &(not match?({:ok, %{errors: []}}, &1)))

    if errors == 0 do
      {:info,
       dgettext("admin", "Synced %{total} skill(s) from %{sources} source(s)",
         total: total,
         sources: length(results)
       )}
    else
      {:error,
       dgettext("admin", "Synced %{total} skill(s) from %{sources} source(s), %{errors} failed",
         total: total,
         sources: length(results),
         errors: errors
       )}
    end
  end

  defp sync_flash(_id, {:ok, %{errors: [], synced: count}}) do
    {:info, dgettext("admin", "Synced %{count} skill(s)", count: count)}
  end

  defp sync_flash(_id, {:ok, %{errors: errors, synced: count}}) do
    {:error,
     dgettext("admin", "Synced %{count} skill(s), %{failed} failed",
       count: count,
       failed: length(errors)
     )}
  end

  defp sync_flash(_id, {:error, reason}) do
    {:error, dgettext("errors", "Sync failed: %{reason}", reason: inspect(reason))}
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  defp load_sources(socket) do
    sources = safe_call(fn -> SkillSources.list() end, [])
    selected = MapSet.intersection(socket.assigns.selected, source_ids(sources))

    assign(socket,
      sources: sources,
      selected: selected,
      managed_counts: SkillSources.managed_counts(),
      loading: false
    )
  end

  defp removal_message(selected, counts) do
    total = Enum.sum(for id <- selected, do: Map.get(counts, id, 0))

    dgettext(
      "admin",
      "Delete %{sources} sources and %{skills} managed skills? Existing plugin packages will retain their copies.",
      sources: MapSet.size(selected),
      skills: total
    )
  end

  defp source_ids(sources), do: MapSet.new(sources, & &1.id)

  defp source_filter_options(values) do
    values
    |> Enum.map(&{&1 || "", &1 || "—"})
    |> Enum.uniq()
    |> Enum.sort()
    |> enum_options()
  end

  defp selected_sources(socket),
    do: Enum.filter(socket.assigns.sources, &MapSet.member?(socket.assigns.selected, &1.id))

  defp put_bulk_result(socket, sources, completed, message) do
    failed = length(sources) - length(completed)

    if failed == 0 do
      put_flash(socket, :info, message)
    else
      put_flash(
        socket,
        :error,
        dgettext("admin", "%{result}. %{count} source(s) failed.", result: message, count: failed)
      )
    end
  end

  defp safe_call(fun, default) do
    fun.()
  rescue
    _ -> default
  end

  defp format_dt(nil), do: dgettext("common", "Never")

  defp format_dt(dt) do
    assigns = %{dt: dt}

    ~H"""
    <.local_time datetime={@dt} />
    """
  end

  defp status_variant("success"), do: "success"
  defp status_variant("partial"), do: "warning"
  defp status_variant("failed"), do: "error"
  defp status_variant("pending"), do: "info"
  defp status_variant(_), do: "ghost"

  defp parse_tags(input) when is_binary(input) do
    input
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_tags(_), do: []

  defp tags_to_string(tags) when is_list(tags), do: Enum.join(tags, ", ")
  defp tags_to_string(_), do: ""

  # ── Template ────────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <%= case @live_action do %>
        <% :index -> %>
          {render_index(assigns)}
        <% :new -> %>
          {render_new(assigns)}
        <% :edit -> %>
          {render_edit(assigns)}
        <% :show -> %>
          {render_index(assigns)}
      <% end %>
    </div>
    """
  end

  defp source_tools(assigns) do
    ~H"""
    <.dm_tooltip :let={tooltip_attrs} content={dgettext("admin", "Export")} position="bottom">
      <.dm_btn {tooltip_attrs}
        variant="ghost"
        size="xs"
        shape="square"
        aria-label={dgettext("admin", "Export skill sources")}
        phx-click="export-sources"
        disabled={@sources == []}
      >
        <.dm_icon name="ui:download" class="w-4 h-4" />
      </.dm_btn>
    </.dm_tooltip>
    <.dm_tooltip :let={tooltip_attrs} content={dgettext("common", "Import")} position="bottom">
      <.dm_btn {tooltip_attrs}
        variant="ghost"
        size="xs"
        shape="square"
        aria-label={dgettext("admin", "Import skill sources")}
        phx-click="toggle-import"
      >
        <.dm_icon name="ui:upload" class="w-4 h-4" />
      </.dm_btn>
    </.dm_tooltip>
    <.dm_tooltip :let={tooltip_attrs} content={dgettext("admin", "Sync all")} position="bottom">
      <.dm_btn {tooltip_attrs}
        variant="ghost"
        size="xs"
        shape="square"
        aria-label={dgettext("admin", "Sync all skill sources")}
        phx-click="sync-all"
        disabled={@syncing_id != nil or not Enum.any?(@sources, &(&1.enabled and &1.source_type == "github"))}
      >
        <.dm_icon name="ui:sync" class={["w-4 h-4", @syncing_id == :all && "animate-spin"]} />
      </.dm_btn>
    </.dm_tooltip>
    <.dm_tooltip :let={tooltip_attrs} content={dgettext("admin", "Add source")} position="bottom">
      <.dm_btn {tooltip_attrs}
        navigate={~p"/skills/upstream/new"}
        variant="primary"
        size="xs"
        shape="square"
        aria-label={dgettext("admin", "Add skill source")}
      >
        <.dm_icon name="ui:add" class="w-4 h-4" />
      </.dm_btn>
    </.dm_tooltip>
    """
  end

  defp render_index(assigns) do
    ~H"""
    <header class="mb-6 grid grid-cols-[minmax(0,1fr)_auto] items-start gap-x-3 gap-y-1">
      <h1 id="skill-upstream-heading" class="text-2xl font-bold">{dgettext("admin", "Upstream Sources")}</h1>
      <div id="skill-upstream-actions" class="ml-auto flex flex-wrap items-start justify-end gap-1">
        <.dm_tooltip :let={attrs} content={dgettext("admin", "Set category")} position="bottom">
          <.dm_btn {attrs}
            id="set-selected-source-category"
            type="button"
            size="xs"
            shape="square"
            disabled={MapSet.size(@selected) == 0}
            variant="ghost"
            aria-label={dgettext("admin", "Set category on selected sources")}
            aria-haspopup="dialog"
            phx-click={JS.push("open-bulk-category") |> JS.push_focus()}
          >
            <.dm_icon name="ui:layers" class="w-4 h-4" />
          </.dm_btn>
        </.dm_tooltip>
        <.dm_tooltip :let={attrs} content={dgettext("common", "Delete")} position="bottom">
          <.dm_btn {attrs}
            id="delete-selected-sources"
            type="button"
            size="xs"
            shape="square"
            disabled={MapSet.size(@selected) == 0}
            variant="error"
            class="btn-ghost btn-error"
            aria-label={dgettext("admin", "Delete selected sources")}
            confirm_title={dgettext("admin", "Delete selected sources")}
            confirm={removal_message(@selected, @managed_counts)}
            confirm_text={dgettext("common", "Delete")}
            confirm_class="btn-error"
            cancel_text={dgettext("common", "Cancel")}
            phx-click="bulk-delete-sources"
            phx-disable-with={dgettext("common", "Deleting…")}
          >
            <.dm_icon name="ui:trash" class="w-4 h-4" />
          </.dm_btn>
        </.dm_tooltip>
        <.source_tools :if={@sources == []} sources={@sources} syncing_id={@syncing_id} />
      </div>
      <p class="col-span-full text-sm text-on-surface-variant">
        {dgettext("admin", "Configure GitHub repositories to sync skills from.")}
        <.link navigate={~p"/skills/upstream/history"} class="link">{dgettext("admin", "Sources and sync history")}</.link>
      </p>
    </header>

    <%!-- Import panel --%>
    <.dm_card :if={@show_import} variant="bordered" class="mb-6">
      <:title>{dgettext("admin", "Import Sources")}</:title>
      <.form for={%{}} phx-submit="import-sources" phx-change="validate-import" class="space-y-4">
        <div>
          <.live_file_input upload={@uploads.import_file} class="file-input file-input-bordered w-full" />
          <p class="mt-1 text-xs text-on-surface-variant">
            {dgettext("admin", "Upload a JSON file exported from another Backplane instance.")}
          </p>
        </div>
        <div :for={entry <- @uploads.import_file.entries} class="text-sm">
          <span class="font-medium">{entry.client_name}</span>
          <span class="text-on-surface-variant ml-2">{Float.round(entry.client_size / 1024, 1)} KB</span>
          <div :for={err <- upload_errors(@uploads.import_file, entry)} class="text-error text-xs">
            {inspect(err)}
          </div>
        </div>
        <div class="flex gap-2">
          <.dm_btn type="submit" variant="primary" size="sm"
            disabled={@uploads.import_file.entries == []}
          >
            {dgettext("common", "Import")}
          </.dm_btn>
          <.dm_btn type="button" size="sm" phx-click="toggle-import">{dgettext("common", "Cancel")}</.dm_btn>
        </div>
      </.form>
    </.dm_card>

    <div :if={@sources == []} class="text-on-surface-variant py-12 text-center">
      {dgettext("admin", "No upstream sources configured yet.")}
    </div>

    <.dm_modal
      :if={@category_form}
      id="upstream-category-modal"
      size="sm"
      phx-hook="OpenAIServiceModal"
      phx-remove={JS.pop_focus()}
      close_label={dgettext("common", "Close")}
    >
      <:title>{dgettext("admin", "Set category on selected sources")}</:title>
      <:body>
        <.form for={@category_form} id="upstream-category-form" phx-submit="bulk-set-category">
          <.dm_input
            field={@category_form[:category]}
            label={dgettext("admin", "Category")}
            helper={dgettext("admin", "Leave blank to use each skill's own category.")}
            autofocus
          />
        </.form>
      </:body>
      <:footer>
        <.dm_btn type="button" variant="ghost" phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
        <.dm_btn type="submit" form="upstream-category-form" variant="primary" phx-disable-with={dgettext("admin", "Saving...")}>
          {dgettext("common", "Save")}
        </.dm_btn>
      </:footer>
    </.dm_modal>

    <div
      :if={@sources != []}
      id="skill-upstream-table-scroll"
      class="min-w-0 w-full overflow-x-auto"
      role="region"
      aria-labelledby="skill-upstream-heading"
      tabindex="0"
    >
      <.admin_data_grid id="skill-upstream-table" data={@sources} selected_count={MapSet.size(@selected)} style="min-width: 55rem" compact hover zebra>
        <:toolbar><.source_tools sources={@sources} syncing_id={@syncing_id} /></:toolbar>
        <:col :let={source} id="selection" label={dgettext("admin", "Select")} header={select_sources_header(assigns)} pin="left" width={40} class="w-px">
          <input
            id={"select-source-#{source.id}"}
            data-grid-row-id={source.id}
            type="checkbox"
            class="checkbox checkbox-sm"
            checked={MapSet.member?(@selected, source.id)}
            aria-label={dgettext("admin", "Select %{name} source", name: source.name)}
            phx-click="toggle-source"
            phx-value-id={source.id}
          />
        </:col>
        <:col :let={source} id="name" label={dgettext("admin", "Source")} pin="left" width={128} sort={%{}}>
          <span class="font-medium wrap-anywhere">{source.name}</span>
        </:col>
        <:col :let={source} id="repository" label={dgettext("admin", "Repository URL")}>
          <a href={source.url} title={source.url} target="_blank" rel="noopener noreferrer" class="wrap-anywhere underline decoration-outline-variant underline-offset-2 hover:decoration-current">
            {source.url}
          </a>
        </:col>
        <:col :let={source} id="source_type" label={dgettext("admin", "Source type")} width={100}
          filter_options={source_filter_options(Enum.map(@sources, & &1.source_type))}>
          <.dm_badge variant="neutral" soft size="sm">{source.source_type}</.dm_badge>
          <span :if={source.source_type != "github"} class="block text-warning">{dgettext("admin", "Unsupported sync. Edit to migrate to GitHub.")}</span>
          <span :if={!source.enabled} class="block">{dgettext("admin", "Sync paused")}</span>
        </:col>
        <:col :let={source} id="branch" label={dgettext("admin", "Branch")} width={128}>
          <code class="text-xs">{source.branch}</code>
        </:col>
        <:col :let={source} id="path" label={dgettext("admin", "Path")} width={128}>
          <code class="text-xs">{if source.path_prefix in [nil, ""], do: "—", else: source.path_prefix}</code>
        </:col>
        <:col :let={source} id="sync_tags" label={dgettext("admin", "Sync Tags")} width={92} class="break-words">
          {if source.sync_tags in [nil, []], do: "—", else: tags_to_string(source.sync_tags)}
        </:col>
        <:col :let={source} id="category" label={dgettext("admin", "Category")} width={100} sort={%{}} class="wrap-anywhere"
          filter_options={source_filter_options(Enum.map(@sources, & &1.category))}>
          <span data-grid-value={source.category || ""}>{source.category || "—"}</span>
        </:col>
        <:col :let={source} id="last_synced_at" label={dgettext("admin", "Last synced")} width={156} value_type="timestamp" filter_operators={~w(range isNull isNotNull)} sort={%{}} class="whitespace-nowrap">
          {format_dt(source.last_synced_at)}
        </:col>
        <:col :let={source} id="status" label={dgettext("common", "Status")} width={108} sort={%{}}
          filter_options={source_filter_options(~w(success partial failed) ++ Enum.map(@sources, & &1.last_sync_status))}>
          <.dm_badge :if={source.last_sync_status} data-grid-value={source.last_sync_status} variant={status_variant(source.last_sync_status)} soft size="sm">
            {source.last_sync_status}
          </.dm_badge>
          <span :if={!source.last_sync_status} data-grid-value="">—</span>
        </:col>
        <:col :let={source} id="sync_error" label={dgettext("admin", "Sync error")} width={180}>
          <details :if={source.last_sync_error} class="mt-1 max-w-xs text-xs text-error">
            <summary class="cursor-pointer">{dgettext("admin", "Sync error")}</summary>
            <p class="mt-1 break-all">{source.last_sync_error}</p>
          </details>
          <span :if={!source.last_sync_error}>—</span>
        </:col>
        <:col :let={source} id="actions" label={dgettext("common", "Actions")} pin="right" width={184}>
          <div class="flex items-center gap-1">
            <.dm_btn :if={source.source_type == "github"} id={"pause-skill-upstream-#{source.id}"} type="button" size="xs" variant="outline" phx-click="set-sync" phx-value-id={source.id} phx-value-enabled={to_string(!source.enabled)}>
              {if source.enabled, do: dgettext("admin", "Pause sync"), else: dgettext("admin", "Resume sync")}
            </.dm_btn>
            <.dm_tooltip :let={tooltip_attrs} content={dgettext("common", "Edit")} position="bottom">
              <.dm_btn {tooltip_attrs}
                id={"edit-skill-upstream-#{source.id}"}
                navigate={~p"/skills/upstream/#{source.id}/edit"}
                size="xs"
                shape="circle"
                variant="outline"
                aria-label={dgettext("admin", "Edit %{name} source", name: source.name)}
              >
                <.dm_icon name="ui:edit" class="w-4 h-4" />
              </.dm_btn>
            </.dm_tooltip>
            <.dm_tooltip :let={tooltip_attrs} content={dgettext("admin", "Sync")} position="bottom">
              <.dm_btn {tooltip_attrs}
                id={"sync-skill-upstream-#{source.id}"}
                type="button"
                size="xs"
                shape="circle"
                variant="outline"
                aria-label={dgettext("admin", "Sync %{name} source", name: source.name)}
                phx-click="sync-source"
                phx-value-id={source.id}
                disabled={@syncing_id != nil or not source.enabled or source.source_type != "github"}
              >
                <.dm_icon name="ui:sync" class={["w-4 h-4", (@syncing_id == source.id or @syncing_id == :all) && "animate-spin"]} />
              </.dm_btn>
            </.dm_tooltip>
          </div>
        </:col>
      </.admin_data_grid>
    </div>
    """
  end

  defp select_sources_header(assigns) do
    assigns = assign(assigns, :all_selected, assigns.selected == source_ids(assigns.sources))

    ~H"""
    <input
      id="select-all-upstreams"
      phx-hook="SkillConfigSelection"
      aria-checked={if not @all_selected and MapSet.size(@selected) > 0, do: "mixed", else: to_string(@all_selected)}
      type="checkbox"
      class="checkbox checkbox-sm"
      checked={@all_selected}
      aria-label={dgettext("admin", "Select all upstream sources")}
      phx-click="toggle-all-sources"
    />
    """
  end

  defp render_new(assigns) do
    ~H"""
    <div class="mb-6">
      <.link navigate={~p"/skills/upstream"} class="inline-flex items-center gap-2 text-sm text-on-surface-variant hover:text-on-surface no-underline">
        <.dm_icon name="ui:arrow-left" class="size-4 shrink-0" />
        {dgettext("admin", "Back to Upstream Sources")}
      </.link>
    </div>

    <.dm_card variant="bordered">
      <:title>{dgettext("admin", "Add Upstream Source")}</:title>
      <.form for={@form} id="skill-source-form" phx-submit="save-source" phx-change="validate-source" class="space-y-4">
        <div class="grid grid-cols-1 gap-4 sm:grid-cols-2">
          <div>
            <.dm_input
              field={@form[:name]}
              label={dgettext("common", "Name")}
              placeholder={dgettext("admin", "My Skills Repo")}
              required
            />
          </div>
          <div>
            <label class="block text-sm font-medium mb-1">{dgettext("common", "Type")}</label>
            <select
              name="skill_source[source_type]"
              class="select select-bordered w-full"
            >
              <option value="github" selected={Phoenix.HTML.Form.input_value(@form, :source_type) == "github"}>GitHub</option>
            </select>
            <p class="mt-1 text-xs text-on-surface-variant">
              {dgettext("admin", "Use owner/repo or a GitHub repository URL. Only GitHub sources can sync.")}
            </p>
          </div>
          <div class="sm:col-span-2">
            <.dm_input
              field={@form[:url]}
              label={dgettext("admin", "Repository URL")}
              placeholder="owner/repo or https://github.com/org/skills-repo"
              required
            />
          </div>
          <div>
            <.outbound_proxy_select :if={@form[:source_type].value == "github"} field={@form[:outbound_proxy_id]} />
            <.dm_input field={@form[:branch]} label={dgettext("admin", "Branch")} placeholder="main" />
          </div>
          <div>
            <.dm_input field={@form[:path_prefix]} label={dgettext("admin", "Path Prefix")} placeholder="skills/" />
          </div>
        </div>

        <.dm_input
          field={@form[:category]}
          label={dgettext("admin", "Category")}
          helper={dgettext("admin", "Leave blank to use each skill's own category.")}
        />

        <.dm_input
          id="skill-source-sync-tags"
          name="skill_source[sync_tags_input]"
          label={dgettext("admin", "Sync Tags")}
          value={@tag_input}
          helper={dgettext("admin", "Comma-separated. These tags will be applied to all synced skills from this source.")}
        />

        <div class="flex gap-2 pt-2">
          <.dm_btn type="submit" variant="primary" size="sm">{dgettext("common", "Create")}</.dm_btn>
          <.dm_btn navigate={~p"/skills/upstream"} size="sm" class="no-underline">{dgettext("common", "Cancel")}</.dm_btn>
        </div>
      </.form>
    </.dm_card>
    """
  end

  defp render_edit(assigns) do
    ~H"""
    <div class="mb-6">
      <.link navigate={~p"/skills/upstream"} class="inline-flex items-center gap-2 text-sm text-on-surface-variant hover:text-on-surface no-underline">
        <.dm_icon name="ui:arrow-left" class="size-4 shrink-0" />
        {dgettext("admin", "Back to Upstream Sources")}
      </.link>
    </div>

    <%!-- Edit form --%>
    <.dm_card variant="bordered" class="mb-6">
      <:title>{dgettext("admin", "Edit Source")}</:title>
      <.form id="edit-skill-source-form" for={@form} phx-submit="update-source" phx-change="validate-source" class="space-y-4">
        <div class="grid grid-cols-1 gap-4 sm:grid-cols-2">
          <div>
            <.dm_input
              field={@form[:name]}
              label={dgettext("common", "Name")}
              placeholder={dgettext("admin", "My Skills Repo")}
              required
            />
          </div>
          <div>
            <label class="block text-sm font-medium mb-1">{dgettext("common", "Type")}</label>
            <select
              name="skill_source[source_type]"
              class="select select-bordered w-full"
            >
              <option value="github" selected={Phoenix.HTML.Form.input_value(@form, :source_type) == "github"}>GitHub</option>
              <option :if={@editing_source.source_type == "git"} value="git" selected={@form[:source_type].value == "git"}>{dgettext("admin", "Git (unsupported)")}</option>
            </select>
            <p class="mt-1 text-xs text-on-surface-variant">
              {dgettext("admin", "Use owner/repo or a GitHub repository URL. Only GitHub sources can sync.")}
            </p>
          </div>
          <div class="sm:col-span-2">
            <.dm_input
              field={@form[:url]}
              label={dgettext("admin", "Repository URL")}
              placeholder="https://github.com/org/skills-repo"
              required
            />
          </div>
          <div>
            <.outbound_proxy_select :if={@form[:source_type].value == "github"} field={@form[:outbound_proxy_id]} />
            <.dm_input field={@form[:branch]} label={dgettext("admin", "Branch")} placeholder="main" />
          </div>
          <div>
            <.dm_input field={@form[:path_prefix]} label={dgettext("admin", "Path Prefix")} placeholder="skills/" />
          </div>
        </div>

        <.dm_input
          field={@form[:category]}
          label={dgettext("admin", "Category")}
          helper={dgettext("admin", "Leave blank to use each skill's own category.")}
        />

        <.dm_input
          id="skill-source-sync-tags"
          name="skill_source[sync_tags_input]"
          label={dgettext("admin", "Sync Tags")}
          value={@tag_input}
          helper={dgettext("admin", "Comma-separated. Saving updates all synced skills from this source.")}
        />

        <div class="flex gap-2 pt-2">
          <.dm_btn type="submit" variant="primary" size="sm">{dgettext("common", "Save")}</.dm_btn>
          <.dm_btn navigate={~p"/skills/upstream"} size="sm" class="no-underline">{dgettext("common", "Cancel")}</.dm_btn>
        </div>
      </.form>
    </.dm_card>

    <%!-- Danger zone --%>
    <.dm_card variant="bordered" class="border-error/30">
      <:title>
        <span class="text-error">{dgettext("admin", "Danger Zone")}</span>
      </:title>
      <div class="flex items-center justify-between">
        <div>
          <div class="text-sm font-medium">{dgettext("admin", "Delete this source")}</div>
          <div class="text-xs text-on-surface-variant">
            {dgettext("admin", "This removes the upstream source and all skills managed by it.")}
          </div>
        </div>
        <.dm_btn
          id="delete-upstream-source"
          type="button"
          size="sm"
          variant="error"
          confirm_title={dgettext("admin", "Delete Source")}
          confirm={
            dgettext("admin", "Delete source %{name} and %{count} managed skills? Existing plugin packages will retain their copies.",
              name: @editing_source.name, count: Map.get(@managed_counts, @editing_source.id, 0)
            )
          }
          confirm_text={dgettext("common", "Delete")}
          confirm_class="btn-error"
          cancel_text={dgettext("common", "Cancel")}
          phx-click="delete-source"
          phx-value-id={@editing_source.id}
        >
          {dgettext("admin", "Delete Source")}
        </.dm_btn>
      </div>
    </.dm_card>
    """
  end
end
