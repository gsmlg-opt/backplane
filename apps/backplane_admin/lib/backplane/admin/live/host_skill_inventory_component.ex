defmodule Backplane.Admin.HostSkillInventoryComponent do
  @moduledoc false

  use Backplane.Admin, :live_component

  import Backplane.Admin.Components.Pagination

  alias Backplane.Admin.Audit
  alias Backplane.Admin.Components.GridQuery
  alias Backplane.Skills.{AgentManage, HostSkillActions}

  @per_page 20

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       page: 1,
       page_size: @per_page,
       query: "",
       statuses: [],
       scope: "all",
       directory: nil,
       refresh_requested: false,
       selected: MapSet.new(),
       confirmation: nil,
       operation: nil,
       result: nil,
       control_result: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    directories = reported_directories(assigns.inventory)

    directory =
      if socket.assigns.directory in directories,
        do: socket.assigns.directory,
        else: List.first(directories)

    rows =
      for directory <- get_in(assigns.inventory, ["directories"]) || [],
          directory["path"] in directories,
          skill <- directory["skills"],
          do: Map.put(skill, "path", directory["path"])

    selected = socket.assigns.selected

    socket =
      socket
      |> assign(assigns)
      |> assign(
        all_rows: rows,
        directory: directory,
        reported_directories: directories
      )
      |> load_page()

    socket =
      if selected == socket.assigns.selected and available?(assigns),
        do: socket,
        else: assign(socket, :confirmation, nil)

    cond do
      not assigns.online or not assigns.controls_supported ->
        {:ok, assign(socket, refresh_requested: false)}

      connected?(socket) and not socket.assigns.refresh_requested and
          is_nil(socket.assigns.operation) ->
        {:ok, socket |> assign(refresh_requested: true) |> start_control(:refresh)}

      true ->
        {:ok, socket}
    end
  end

  @impl true
  def handle_event("directory", %{"path" => path}, socket) do
    if path in socket.assigns.reported_directories and
         is_nil(socket.assigns.operation) and is_nil(socket.assigns.confirmation) do
      {:noreply,
       socket
       |> assign(directory: path, selected: MapSet.new(), page: 1)
       |> load_page()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("scope", %{"scope" => scope}, socket)
      when scope in ["all", "local", "synced"] do
    if socket.assigns.operation || socket.assigns.confirmation do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> assign(scope: scope, statuses: [], selected: MapSet.new(), page: 1)
       |> load_page()}
    end
  end

  def handle_event(
        event,
        _,
        %{assigns: %{operation: operation, confirmation: confirmation}} = socket
      )
      when event in ["filter", "page"] and (not is_nil(operation) or not is_nil(confirmation)),
      do: {:noreply, socket}

  def handle_event("filter", %{"query" => query} = params, socket) when is_binary(query) do
    statuses = Enum.filter(GridQuery.enum_values(params["status"]), &(&1 in ~w(synced local)))
    {:noreply, socket |> assign(query: query, statuses: statuses, page: 1) |> load_page()}
  end

  def handle_event("page", %{"page_size" => value}, socket) do
    current_size = socket.assigns.page_size

    case page_size(value, current_size) do
      ^current_size -> {:noreply, socket}
      size -> {:noreply, socket |> assign(page: 1, page_size: size) |> load_page()}
    end
  end

  def handle_event("page", %{"current" => value}, socket) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page >= 1 and page <= socket.assigns.pages ->
        {:noreply, socket |> assign(:page, page) |> load_page()}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("page", _params, socket), do: {:noreply, socket}

  def handle_event(
        event,
        _,
        %{assigns: %{operation: operation, confirmation: confirmation}} = socket
      )
      when event in ["toggle-entry", "toggle-page", "toggle-all", "clear-selection"] and
             (not is_nil(operation) or not is_nil(confirmation)),
      do: {:noreply, socket}

  def handle_event("toggle-entry", %{"path" => path, "name" => name}, socket) do
    entry = %{"path" => path, "name" => name}

    if MapSet.member?(socket.assigns.page_entries, entry) do
      {:noreply,
       assign(socket, :selected, toggle_set(socket.assigns.selected, MapSet.new([entry])))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle-page", _, socket) do
    {:noreply,
     assign(socket, :selected, toggle_set(socket.assigns.selected, socket.assigns.page_entries))}
  end

  def handle_event("toggle-all", _, socket) do
    {:noreply,
     assign(socket, :selected, toggle_set(socket.assigns.selected, socket.assigns.matches))}
  end

  def handle_event("clear-selection", _, socket),
    do: {:noreply, assign(socket, :selected, MapSet.new())}

  def handle_event("cancel", _, socket), do: {:noreply, assign(socket, :confirmation, nil)}

  def handle_event(
        event,
        _,
        %{assigns: %{online: true, controls_supported: true, operation: nil, confirmation: nil}} =
          socket
      )
      when event in ["refresh", "sync"] do
    {:noreply, start_control(socket, if(event == "refresh", do: :refresh, else: :sync))}
  end

  def handle_event("prepare-reset", _, socket) do
    if reset_available?(socket.assigns) and is_nil(socket.assigns.confirmation),
      do: {:noreply, start_control(socket, :prepare_reset)},
      else: {:noreply, socket}
  end

  def handle_event("confirm-reset", _, %{assigns: %{confirmation: {:reset, preview}}} = socket) do
    if reset_available?(socket.assigns),
      do: {:noreply, start_control(socket, :reset, preview)},
      else: {:noreply, socket}
  end

  def handle_event(event, _, socket) when event in ["refresh", "sync", "confirm-reset"],
    do: {:noreply, socket}

  def handle_event(event, _, socket) when event in ["upload", "delete", "confirm-delete"] do
    %{confirmation: confirmation, selected: selected} = socket.assigns

    cond do
      not available?(socket.assigns) or socket.assigns.operation != nil or
          MapSet.size(selected) == 0 ->
        {:noreply, socket}

      event == "confirm-delete" and is_list(confirmation) ->
        {:noreply, start_action(socket, :delete, confirmation)}

      event == "delete" and is_nil(confirmation) ->
        {:noreply, assign(socket, :confirmation, sorted_entries(selected))}

      event == "upload" and is_nil(confirmation) ->
        {:noreply, start_action(socket, :upload, sorted_entries(selected))}

      true ->
        {:noreply, socket}
    end
  end

  defp reset_available?(assigns),
    do: available?(assigns) and assigns.controls_supported and is_nil(assigns.operation)

  defp start_control(socket, action, preview \\ nil) do
    host_id = socket.assigns.host.id

    socket
    |> assign(operation: action, confirmation: nil, control_result: nil, result: nil)
    |> start_async({:control, action}, fn ->
      case action do
        :prepare_reset ->
          HostSkillActions.prepare_reset(host_id)

        :reset ->
          Audit.record("host_agent.skills.reset_requested", "host_agent", host_id)
          HostSkillActions.reset(host_id, preview)

        _ ->
          AgentManage.skill_action_request(host_id, %{"operation" => Atom.to_string(action)})
      end
    end)
  end

  defp start_action(socket, action, entries) do
    host_id = socket.assigns.host.id

    socket
    |> assign(operation: action, confirmation: nil, result: nil, control_result: nil)
    |> start_async(action, fn ->
      result = HostSkillActions.run(host_id, action, entries)

      if result.succeeded != [],
        do: Audit.record("host_agent.skills.#{action}", "host_agent", host_id)

      result
    end)
  end

  @impl true
  def handle_async({:control, :prepare_reset}, {:ok, {:ok, preview}}, socket) do
    {:noreply, assign(socket, operation: nil, confirmation: {:reset, preview})}
  end

  def handle_async({:control, action}, {:ok, outcome}, socket) do
    {:noreply, assign(socket, operation: nil, control_result: {action, outcome})}
  end

  def handle_async({:control, action}, {:exit, _reason}, socket) do
    {:noreply, assign(socket, operation: nil, control_result: {action, {:error, :unconfirmed}})}
  end

  def handle_async(action, {:ok, %{succeeded: succeeded, failed: failed}}, socket) do
    succeeded = MapSet.new(succeeded)

    rows =
      Enum.flat_map(socket.assigns.all_rows, fn skill ->
        case {action, MapSet.member?(succeeded, entry(skill))} do
          {:delete, true} -> []
          {:upload, true} -> [Map.put(skill, "managed", true)]
          _ -> [skill]
        end
      end)

    {:noreply,
     socket
     |> assign(
       operation: nil,
       all_rows: rows,
       result: %{action: action, succeeded: sorted_entries(succeeded), failed: failed},
       selected: MapSet.difference(socket.assigns.selected, succeeded)
     )
     |> load_page()}
  end

  def handle_async(action, {:exit, _reason}, socket) do
    failed = Enum.map(sorted_entries(socket.assigns.selected), &{&1, :unconfirmed})

    {:noreply,
     assign(socket, operation: nil, result: %{action: action, succeeded: [], failed: failed})}
  end

  defp toggle_set(selected, entries) do
    if MapSet.subset?(entries, selected),
      do: MapSet.difference(selected, entries),
      else: MapSet.union(selected, entries)
  end

  defp sorted_entries(entries), do: Enum.sort_by(entries, &{&1["path"], &1["name"]})

  defp available?(assigns),
    do:
      assigns.online and assigns.actions_supported and not assigns.inventory_stale and
        not is_nil(assigns.inventory)

  defp load_page(socket) do
    %{query: query, statuses: statuses, page_size: page_size, scope: scope} = socket.assigns
    query = query |> String.trim() |> String.downcase()
    managed_values = Enum.map(statuses, &(&1 == "synced"))

    directory_rows =
      Enum.filter(socket.assigns.all_rows, &(&1["path"] == socket.assigns.directory))

    rows =
      for skill <- directory_rows,
          scope == "all" or skill["managed"] == (scope == "synced"),
          statuses == [] or skill["managed"] in managed_values,
          String.contains?(String.downcase(skill["name"]), query),
          do: skill

    matches = MapSet.new(rows, &entry/1)
    total = length(rows)
    last_page = pages(total, page_size)
    page = min(socket.assigns.page, last_page)
    rows = Enum.slice(rows, (page - 1) * page_size, page_size)

    assign(socket,
      page: page,
      directory_rows: directory_rows,
      selected: MapSet.intersection(socket.assigns.selected, matches),
      pages: last_page,
      total: total,
      rows: rows,
      matches: matches,
      page_entries: MapSet.new(rows, &entry/1)
    )
  end

  defp reported_directories(%{"active_directories" => paths}) when is_list(paths),
    do: Enum.uniq(paths)

  defp reported_directories(%{"active_directory" => path}) when is_binary(path), do: [path]
  defp reported_directories(_inventory), do: []
  defp entry(skill), do: Map.take(skill, ["path", "name"])

  defp checkbox_id(skill) do
    key = :erlang.term_to_binary({skill["path"], skill["name"]})
    "host-skill-select-" <> Base.url_encode64(:crypto.hash(:sha256, key), padding: false)
  end

  defp failure_message(:inventory_changed),
    do: dgettext("errors", "The inventory changed. Review the list again.")

  defp failure_message(:no_deployment_directory),
    do: dgettext("errors", "Configure a deployment directory before initializing skills.")

  defp failure_message(:incomplete_inventory),
    do: dgettext("errors", "A complete inventory and a deployment directory are required.")

  defp failure_message(:delete_failed),
    do: dgettext("errors", "Some skills could not be deleted. Sync did not start.")

  defp failure_message(:cleanup_failed),
    do: dgettext("errors", "Check the host for remaining .backplane-skill-delete directories.")

  defp failure_message(:recovery_needed),
    do:
      dgettext(
        "errors",
        "Some originals could not be restored. Check .backplane-skill-delete.* in the skill directories before retrying."
      )

  defp failure_message(:sync_failed),
    do: dgettext("errors", "Sync failed. Check the inventory and retry sync.")

  defp failure_message(reason) when reason in [:not_connected, :disconnected, :offline],
    do: dgettext("errors", "The Host Agent disconnected.")

  defp failure_message(reason) when reason in [:unsupported, :unsupported_operation],
    do: dgettext("errors", "This Host Agent does not support the action.")

  defp failure_message(reason) when reason in [:timeout, :unconfirmed],
    do: dgettext("errors", "The outcome was not confirmed. Check the host before retrying.")

  defp failure_message(reason) when reason in [:enoent, :not_found],
    do: dgettext("errors", "The skill is no longer available on this host.")

  defp failure_message(:not_reported),
    do: dgettext("errors", "This skill is missing from the host's latest inventory.")

  defp failure_message(:stale_skill),
    do: dgettext("errors", "The skill changed on the host. Wait for a new inventory and retry.")

  defp failure_message(:adoption_failed),
    do:
      dgettext(
        "errors",
        "Uploaded to the library, but the host could not mark this skill as synced. Refresh and retry."
      )

  defp failure_message(:slug_conflict),
    do: dgettext("errors", "A skill with this slug already exists in the catalog.")

  defp failure_message(:busy),
    do: dgettext("errors", "Another skill operation is already in progress on this host.")

  defp failure_message({:error, reason}), do: failure_message(reason)
  defp failure_message(reason) when is_atom(reason), do: Phoenix.Naming.humanize(reason)
  defp failure_message(_reason), do: dgettext("errors", "The action failed.")

  defp selection_header(assigns) do
    ~H"""
    <input id="host-skill-select-page" type="checkbox" class="checkbox checkbox-sm" phx-hook="SkillConfigSelection"
      aria-label={dgettext("admin", "Select all skills on this page")} aria-checked={@selection_state}
      checked={@selection_state == "true"} disabled={@locked or @rows == []} phx-target={@myself} phx-click="toggle-page" />
    """
  end

  @impl true
  def render(assigns) do
    count = MapSet.size(assigns.selected)
    page_selected = MapSet.size(MapSet.intersection(assigns.page_entries, assigns.selected))

    selection_state =
      cond do
        page_selected == 0 -> "false"
        page_selected == MapSet.size(assigns.page_entries) -> "true"
        true -> "mixed"
      end

    assigns =
      assign(assigns,
        count: count,
        local_count: Enum.count(assigns.directory_rows, &(!&1["managed"])),
        all_selected: MapSet.subset?(assigns.matches, assigns.selected),
        reset_available: reset_available?(assigns),
        selection_state: selection_state,
        locked: assigns.operation != nil or assigns.confirmation != nil,
        available: available?(assigns)
      )

    ~H"""
    <div id={@id} class="space-y-3">
      <header class="flex flex-wrap items-center justify-between gap-2">
        <h2 id="host-skill-inventory-heading" class="text-xl font-semibold">{dgettext("admin", "Installed on this host")}</h2>
        <.dm_btn id="configure-host-skills" type="button" variant="primary" aria-haspopup="dialog"
          size="sm"
          phx-click={JS.push("configure", target: @configure_target) |> JS.push_focus()}>
          <.dm_mdi name="cog-outline" class="size-4" aria-hidden="true" />
          {dgettext("admin", "Configure deployment")}
        </.dm_btn>
      </header>
      <.dm_alert :if={@notice} variant="success" role="status" compact>{@notice}</.dm_alert>
      <p :if={not @online or not @controls_supported} class="text-sm text-on-surface-variant">
        {if @online, do: dgettext("admin", "Update this Host Agent to refresh or sync skills on demand."),
          else: dgettext("admin", "Connect this Host Agent to refresh or sync skills.")}
      </p>
      <p :if={@inventory && @reported_directories == []} id="host-skill-active-directory" class="text-sm text-on-surface-variant">
        {dgettext("admin", "No sync directories reported. Configure deployment or refresh the Host Agent inventory.")}
      </p>
      <p :if={@inventory && @inventory_stale} class="text-sm text-warning">{dgettext("admin", "Showing the last reported inventory.")}</p>
      <p :if={get_in(@inventory, ["truncated"])} class="text-sm text-warning">{dgettext("admin", "The host inventory reached its reporting limit.")}</p>
      <p :for={directory <- get_in(@inventory, ["directories"]) || []} :if={directory["path"] == @directory and directory["status"] == "unavailable"} class="text-sm text-warning wrap-anywhere">
        {dgettext("admin", "Could not read %{path}", path: directory["path"])}
      </p>

      <p :if={@inventory && !@available} role="status" class="text-sm text-warning">
        <%= cond do %>
          <% not @online -> %>{dgettext("admin", "Connect this Host Agent to upload or delete installed skills.")}
          <% not @actions_supported -> %>{dgettext("admin", "This Host Agent does not support uploading or deleting installed skills.")}
          <% true -> %>{dgettext("admin", "Waiting for an inventory from the current connection before enabling host actions.")}
        <% end %>
      </p>
      <p :if={@operation} role="status" class="text-sm">
        <%= case @operation do %>
          <% :refresh -> %>{dgettext("admin", "Refreshing installed skills…")}
          <% :prepare_reset -> %>{dgettext("admin", "Checking all skill directories…")}
          <% :reset -> %>{dgettext("admin", "Removing installed skills and syncing from Backplane…")}
          <% :sync -> %>{dgettext("admin", "Syncing skills from cloud…")}
          <% :delete -> %>{dgettext("admin", "Deleting %{count} selected skills…", count: @count)}
          <% :upload -> %>{dgettext("admin", "Uploading %{count} selected skills…", count: @count)}
        <% end %>
      </p>
      <.action_result :if={@result} result={@result} />
      <.control_feedback :if={@control_result} result={@control_result} />

      <.dm_tab :if={@reported_directories != []} id="host-skill-directory-tabs" active_tab_name={@directory}
        header_class="max-w-full overflow-x-auto" content_class="space-y-3 pt-3">
        <:tab :for={path <- @reported_directories} name={path} class="max-w-full shrink-0 h-auto! py-2 font-mono text-xs"
          phx_click={JS.push("directory", target: @myself, value: %{path: path})}><span class="whitespace-normal wrap-anywhere">{path}</span></:tab>
        <:tab_content :for={path <- @reported_directories} name={path}>
          <.directory_skills {assigns} />
        </:tab_content>
      </.dm_tab>
      <.directory_skills :if={@reported_directories == []} {assigns} />
      <.dm_modal :if={match?({:reset, _}, @confirmation)} id="host-skill-reset-modal" phx-hook="OpenAIServiceModal" phx-target={@myself}
        phx-remove={JS.dispatch("click", to: "#host-skill-reset-modal .dialog-close") |> JS.focus(to: "#init-host-skills")}
        close_label={dgettext("common", "Close")}>
        <:title>{dgettext("admin", "Initialize skills on %{host}", host: @host.name)}</:title>
        <:body class="space-y-3">
          <p>{dgettext("admin", "Replace all %{count} reported skill directories, including local skills, with the skills configured in Backplane?", count: length(elem(@confirmation, 1).entries))}</p>
          <p class="text-error">{dgettext("admin", "This includes all pages and directories, regardless of filters. Upload local skills you want to keep before continuing.")}</p>
          <ul class="max-h-60 overflow-y-auto">
            <li :for={entry <- elem(@confirmation, 1).entries}><code class="wrap-anywhere">{Path.join(entry["path"], entry["name"])}</code></li>
          </ul>
        </:body>
        <:footer>
          <.dm_btn type="button" variant="ghost" autofocus phx-target={@myself} phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
          <.dm_btn type="button" id="confirm-host-skill-reset" variant="error" disabled={not @reset_available}
            phx-target={@myself} phx-click="confirm-reset">{dgettext("admin", "Delete all and sync")}</.dm_btn>
        </:footer>
      </.dm_modal>
      <.dm_modal :if={is_list(@confirmation)} id="host-skill-delete-modal" phx-hook="OpenAIServiceModal"
        phx-remove={JS.dispatch("click", to: "#host-skill-delete-modal .dialog-close") |> JS.pop_focus()} close_label={dgettext("common", "Close")}>
        <:title>{dgettext("admin", "Delete installed skills")}</:title>
        <:body class="space-y-3">
          <p>{dngettext("admin", "Permanently delete this skill directory from %{host}?",
            "Permanently delete these %{count} skill directories from %{host}?", length(@confirmation), host: @host.name)}</p>
          <p :if={Enum.any?(@all_rows, &(&1["managed"] && MapSet.member?(@selected, entry(&1))))} class="text-sm text-on-surface-variant">
            {dgettext("admin", "Skills selected for deployment may be installed again on the next sync.")}
          </p>
          <ul class="max-h-60 overflow-y-auto">
            <li :for={entry <- @confirmation}><code class="wrap-anywhere">{Path.join(entry["path"], entry["name"])}</code></li>
          </ul>
        </:body>
        <:footer>
          <.dm_btn type="button" variant="ghost" autofocus phx-target={@myself} phx-click="cancel">{dgettext("common", "Cancel")}</.dm_btn>
          <.dm_btn type="button" id="confirm-host-skill-delete" variant="error" disabled={not @available}
            phx-target={@myself} phx-click="confirm-delete">{dgettext("admin", "Delete (%{count})", count: length(@confirmation))}</.dm_btn>
        </:footer>
      </.dm_modal>
    </div>
    """
  end

  defp directory_skills(assigns) do
    ~H"""
      <div class="flex flex-wrap items-center gap-2">
        <.dm_btn :for={{scope, label, count} <- [
          {"all", dgettext("admin", "All"), length(@directory_rows)},
          {"local", dgettext("admin", "Unsynced"), @local_count},
          {"synced", dgettext("admin", "Synced"), length(@directory_rows) - @local_count}
        ]} type="button" id={"host-skills-#{scope}"} variant={if @scope == scope, do: "primary", else: "ghost"}
          aria-pressed={to_string(@scope == scope)} size="sm" disabled={@locked}
          phx-target={@myself} phx-click="scope" phx-value-scope={scope}>{label} ({count})</.dm_btn>
        <.dm_btn id="host-skill-select-all" type="button" size="sm" variant="ghost" disabled={@locked or @total == 0}
          phx-target={@myself} phx-click="toggle-all">
          {if @all_selected and @total > 0, do: dgettext("admin", "Deselect all matches"), else: dgettext("admin", "Select all %{count}", count: @total)}
        </.dm_btn>
      </div>
      <p :if={@scope == "local"} class="text-sm text-on-surface-variant">
        {dgettext("admin", "Upload these unsynced skills to add them to")}
        <.link navigate={~p"/skills/upload"} class="link">{dgettext("admin", "Upload Skills")}</.link>.
        {dgettext("admin", "A successful upload marks the host copy as synced and managed by Backplane for future synchronization.")}
      </p>
      <div class="overflow-x-auto" role="region" aria-labelledby="host-skill-inventory-heading" tabindex="0">
        <.admin_data_grid id="host-installed-skills" show_empty data={@rows} class="w-full" aria-labelledby="host-skill-inventory-heading" compact hover server_page keyword_field="query" filter_event="filter" filter_target={@myself}
          filter_values={%{"query" => @query, "status" => @statuses}}>
          <:toolbar>
            <.dm_tooltip :for={{id, event, icon, label, disabled} <- [
              {"refresh-host-skills", "refresh", "refresh", dgettext("admin", "Refresh from agent"), not @online or not @controls_supported},
              {"sync-host-skills", "sync", "sync", dgettext("admin", "Sync all configured skills from Backplane"), not @online or not @controls_supported},
              {"init-host-skills", "prepare-reset", "restore", dgettext("admin", "Initialize skills"), not @reset_available}
            ]} :let={attrs} content={label} position="bottom">
              <.dm_btn {attrs} id={id} type="button" variant="ghost" size="xs" shape="circle" aria-label={label}
                aria-haspopup={if event == "prepare-reset", do: "dialog"}
                disabled={disabled or @locked} phx-target={@myself} phx-click={event}>
                <.dm_mdi name={icon} class="size-4" aria-hidden="true" />
              </.dm_btn>
            </.dm_tooltip>
            <.dm_tooltip :let={attrs} id="host-skill-clear-selection-tip" content={dgettext("admin", "Clear selection")} position="bottom">
              <.dm_btn {attrs} id="host-skill-clear-selection" type="button" size="xs" shape="circle" variant="ghost"
                aria-label={dgettext("admin", "Clear skill selection")} disabled={@locked or @count == 0}
                phx-target={@myself} phx-click="clear-selection">
                <.dm_mdi name="close" class="size-4" aria-hidden="true" />
              </.dm_btn>
            </.dm_tooltip>
            <.dm_tooltip :let={attrs} id="host-skill-upload-selected-tip" content={dgettext("admin", "Upload selected skills")} position="bottom">
              <.dm_btn {attrs} id="host-skill-upload-selected" type="button" size="xs" shape="circle" variant="outline"
                aria-label={dgettext("admin", "Upload selected skills")} disabled={not @available or @locked or @count == 0}
                phx-target={@myself} phx-click="upload">
                <.dm_mdi name="upload" class="size-4" aria-hidden="true" />
              </.dm_btn>
            </.dm_tooltip>
            <.dm_tooltip :let={attrs} id="host-skill-delete-selected-tip" content={dgettext("admin", "Delete selected skills")} position="bottom">
              <.dm_btn {attrs} id="host-skill-delete-selected" type="button" size="xs" shape="circle" variant="error"
                aria-label={dgettext("admin", "Delete selected skills")} aria-haspopup="dialog"
                disabled={not @available or @locked or @count == 0} phx-click={JS.push("delete", target: @myself) |> JS.push_focus()}>
                <.dm_mdi name="delete" class="size-4" aria-hidden="true" />
              </.dm_btn>
            </.dm_tooltip>
          </:toolbar>
          <:col :let={skill} label={dgettext("admin", "Select")} header={selection_header(assigns)} class="w-px">
            <input id={checkbox_id(skill)} type="checkbox" class="checkbox checkbox-sm"
              aria-label={dgettext("admin", "Select %{name} in %{path}", name: skill["name"], path: skill["path"])}
              checked={MapSet.member?(@selected, entry(skill))} disabled={@locked}
              phx-target={@myself} phx-click="toggle-entry" phx-value-path={skill["path"]} phx-value-name={skill["name"]} />
          </:col>
          <:col :let={skill} label={dgettext("admin", "Skill")} class="min-w-28 wrap-anywhere">
            {skill["name"]}
          </:col>
          <:col :let={skill} label={dgettext("admin", "Sync status")} filter_field="status"
            filter_options={[%{value: "synced", label: dgettext("admin", "Synced")}, %{value: "local", label: dgettext("admin", "Unsynced")}]}>
            {if skill["managed"], do: dgettext("admin", "Synced"), else: dgettext("admin", "Unsynced")}
          </:col>
          <:col :let={skill} label={dgettext("admin", "Disable model invocation")} width={196}>
            {case skill["disable_model_invocation"] do
              true -> dgettext("common", "Yes")
              false -> dgettext("common", "No")
              nil -> "—"
            end}
          </:col>
        </.admin_data_grid>
        <p :if={@rows == []} role="status" class="p-3 text-sm text-on-surface-variant">
          <%= cond do %>
            <% is_nil(@inventory) and not @online -> %>{dgettext("admin", "This Host Agent is offline. Installed skills will appear after it connects and reports its inventory.")}
            <% is_nil(@inventory) -> %>{dgettext("admin", "Waiting for a skill inventory from this Host Agent.")}
            <% @query == "" and @statuses == [] -> %>{dgettext("admin", "No skills found in this sync directory.")}
            <% true -> %>{dgettext("admin", "No installed skills match these filters.")}
          <% end %>
        </p>
      </div>
      <.pagination id="host-skill-inventory-pages" refresh_event="refresh" refresh_disabled={not @online or not @controls_supported or @locked} selected_count={@count} page={@page} page_size={@page_size} total={@total} target={@myself} />
    """
  end

  defp control_feedback(%{result: {:refresh, {:ok, _report}}} = assigns) do
    ~H"""
    <p role="status" id="host-skill-control-result" class="text-sm text-success">{dgettext("admin", "Installed skills refreshed.")}</p>
    """
  end

  defp control_feedback(%{result: {action, {:ok, counts}}} = assigns)
       when action in [:sync, :reset] do
    assigns = assign(assigns, :counts, counts)

    ~H"""
    <div id="host-skill-control-result" role="status" class="space-y-2 text-sm">
      <p :if={@counts["failed"] > 0} class="text-error">{dgettext("admin", "Cloud sync finished with failures.")}</p>
      <p :if={@counts["conflicts"] > 0} class="text-warning">{dgettext("admin", "Local skills with the same name were kept.")}</p>
      <p :if={@counts["failed"] == 0 and @counts["conflicts"] == 0} class="text-success">{dgettext("admin", "Cloud sync complete.")}</p>
      <dl class="flex flex-wrap gap-x-4 gap-y-1">
        <div :for={{field, label} <- [
          {"installed", dgettext("admin", "Installed")}, {"updated", dgettext("admin", "Updated")},
          {"removed", dgettext("admin", "Removed")}, {"unchanged", dgettext("admin", "Unchanged")},
          {"conflicts", dgettext("admin", "Conflicts")}, {"failed", dgettext("admin", "Failed")}
        ]} class="flex gap-1"><dt>{label}</dt><dd>{@counts[field]}</dd></div>
      </dl>
    </div>
    """
  end

  defp control_feedback(%{result: {action, {:error, reason}}} = assigns) do
    assigns = assign(assigns, action: action, reason: reason)

    ~H"""
    <p role="alert" id="host-skill-control-result" class="text-sm text-error">
      <strong>{case @action do
        :refresh -> dgettext("common", "Refresh")
        :sync -> dgettext("admin", "Sync from cloud")
        _ -> dgettext("admin", "Initialize skills")
      end}</strong> —
      {failure_message(@reason)}
    </p>
    """
  end

  defp action_result(assigns) do
    ~H"""
    <div id="host-skill-action-result" class="space-y-2 text-sm" role="status">
      <p>
        {if @result.action == :delete, do: dgettext("admin", "Deleted %{count}.", count: length(@result.succeeded)),
          else: dgettext("admin", "Uploaded %{count}.", count: length(@result.succeeded))}
        <span :if={@result.failed != []} class="text-error">{dgettext("admin", "Failed %{count}.", count: length(@result.failed))}</span>
      </p>
      <details :if={@result.succeeded != []}>
        <summary>{dgettext("admin", "Successful skills")}</summary>
        <ul><li :for={entry <- @result.succeeded}><code class="wrap-anywhere">{Path.join(entry["path"], entry["name"])}</code></li></ul>
      </details>
      <ul :if={@result.failed != []}>
        <li :for={{entry, reason} <- @result.failed} class="wrap-anywhere">
          <code>{Path.join(entry["path"], entry["name"])}</code> — {failure_message(reason)}
        </li>
      </ul>
      <.link :if={@result.action == :upload} navigate={~p"/skills/upload"} class="link">{dgettext("admin", "View uploaded skills")}</.link>
    </div>
    """
  end
end
