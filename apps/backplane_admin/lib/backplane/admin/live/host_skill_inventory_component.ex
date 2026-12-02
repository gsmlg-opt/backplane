defmodule Backplane.Admin.HostSkillInventoryComponent do
  @moduledoc false

  use Backplane.Admin, :live_component

  import Backplane.Admin.Components.Pagination

  alias Backplane.Admin.Audit
  alias Backplane.Skills.{AgentManage, HostSkillActions}

  @per_page 20

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       page: 1,
       page_size: @per_page,
       query: "",
       status: "all",
       selected: MapSet.new(),
       confirmation: nil,
       operation: nil,
       result: nil,
       control_result: nil
     )}
  end

  @impl true
  def update(assigns, socket) do
    rows =
      for directory <- get_in(assigns.inventory, ["directories"]) || [],
          skill <- directory["skills"],
          do: Map.put(skill, "path", directory["path"])

    selected = socket.assigns.selected

    current_selection =
      if socket.assigns.operation not in [:delete, :upload] and not assigns.inventory_stale and
           assigns.inventory do
        MapSet.intersection(selected, MapSet.new(rows, &entry/1))
      else
        selected
      end

    socket =
      socket
      |> assign(assigns)
      |> assign(
        all_rows: rows,
        selected: current_selection,
        reported_directories: reported_directories(assigns.inventory)
      )
      |> load_page()

    if selected == current_selection and available?(assigns),
      do: {:ok, socket},
      else: {:ok, assign(socket, :confirmation, nil)}
  end

  @impl true
  def handle_event("filter", %{"query" => query} = params, socket) when is_binary(query) do
    status = if params["status"] in ["synced", "local"], do: params["status"], else: "all"
    {:noreply, socket |> assign(query: query, status: status, page: 1) |> load_page()}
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
      when event in ["toggle-entry", "toggle-page", "clear-selection"] and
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
    host_id = socket.assigns.host.id
    action = if event == "refresh", do: :refresh, else: :sync

    {:noreply,
     socket
     |> assign(operation: action, control_result: nil, result: nil)
     |> start_async({:control, action}, fn ->
       AgentManage.skill_action_request(host_id, %{"operation" => event})
     end)}
  end

  def handle_event(event, _, socket) when event in ["refresh", "sync"], do: {:noreply, socket}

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
  def handle_async({:control, action}, {:ok, outcome}, socket) do
    {:noreply, assign(socket, operation: nil, control_result: {action, outcome})}
  end

  def handle_async({:control, action}, {:exit, _reason}, socket) do
    {:noreply, assign(socket, operation: nil, control_result: {action, {:error, :unconfirmed}})}
  end

  def handle_async(action, {:ok, %{succeeded: succeeded, failed: failed}}, socket) do
    {:noreply,
     assign(socket,
       operation: nil,
       result: %{action: action, succeeded: succeeded, failed: failed},
       selected: MapSet.difference(socket.assigns.selected, MapSet.new(succeeded))
     )}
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
    %{query: query, status: status, page_size: page_size} = socket.assigns
    query = query |> String.trim() |> String.downcase()
    managed = %{"all" => nil, "synced" => true, "local" => false}[status]

    rows =
      for skill <- socket.assigns.all_rows,
          is_nil(managed) or managed == skill["managed"],
          String.contains?(String.downcase(skill["name"]), query) or
            String.contains?(String.downcase(skill["path"]), query),
          do: skill

    total = length(rows)
    last_page = pages(total, page_size)
    page = min(socket.assigns.page, last_page)
    rows = Enum.slice(rows, (page - 1) * page_size, page_size)

    assign(socket,
      page: page,
      pages: last_page,
      total: total,
      rows: rows,
      page_entries: MapSet.new(rows, &entry/1)
    )
  end

  defp reported_directories(%{"active_directories" => paths}) when is_list(paths), do: paths
  defp reported_directories(%{"active_directory" => path}) when is_binary(path), do: [path]
  defp reported_directories(_inventory), do: nil
  defp entry(skill), do: Map.take(skill, ["path", "name"])

  defp checkbox_id(skill) do
    key = :erlang.term_to_binary({skill["path"], skill["name"]})
    "host-skill-select-" <> Base.url_encode64(:crypto.hash(:sha256, key), padding: false)
  end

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
        selection_state: selection_state,
        locked: assigns.operation != nil or assigns.confirmation != nil,
        available: available?(assigns)
      )

    ~H"""
    <div id={@id} class="space-y-3">
      <header class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-2 sm:grid-cols-[minmax(0,1fr)_auto_auto]">
        <h2 id="host-skill-inventory-heading" class="text-xl font-semibold">{dgettext("admin", "Installed on this host")}</h2>
        <.dm_btn id="configure-host-skills" type="button" variant="primary" aria-haspopup="dialog"
          class="col-span-2 row-start-2 justify-self-end sm:col-span-1 sm:col-start-2 sm:row-start-1"
          phx-click={JS.push("configure", target: @configure_target) |> JS.push_focus()}>
          <.dm_mdi name="cog-outline" class="size-4" aria-hidden="true" />
          {dgettext("admin", "Configure deployment")}
        </.dm_btn>
        <div class="col-start-2 row-start-1 flex items-center justify-end gap-2 sm:col-start-3">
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
        </div>
      </header>
      <.dm_alert :if={@notice} variant="success" role="status" compact>{@notice}</.dm_alert>
      <div class="flex flex-wrap gap-2">
        <.dm_btn id="refresh-host-skills" type="button" size="sm" variant="outline" disabled={not @online or not @controls_supported or @locked}
          phx-target={@myself} phx-click="refresh">{dgettext("common", "Refresh")}</.dm_btn>
        <.dm_btn id="sync-host-skills" type="button" size="sm" variant="outline" disabled={not @online or not @controls_supported or @locked}
          phx-target={@myself} phx-click="sync">{dgettext("admin", "Sync from cloud")}</.dm_btn>
      </div>
      <p :if={not @online or not @controls_supported} class="text-sm text-on-surface-variant">
        {if @online, do: dgettext("admin", "Update this Host Agent to refresh or sync skills on demand."),
          else: dgettext("admin", "Connect this Host Agent to refresh or sync skills.")}
      </p>
      <div :if={@reported_directories} id="host-skill-active-directory" class="flex flex-wrap items-baseline gap-x-3 gap-y-1 text-sm">
        <span>{dgettext("admin", "Reported deployment directories")}</span>
        <code :for={path <- @reported_directories} class="wrap-anywhere">{path}</code>
        <span :if={@reported_directories == []}>{dgettext("common", "None")}</span>
      </div>
      <p :if={@inventory && @inventory_stale} class="text-sm text-warning">{dgettext("admin", "Showing the last reported inventory.")}</p>
      <p :if={get_in(@inventory, ["truncated"])} class="text-sm text-warning">{dgettext("admin", "The host inventory reached its reporting limit.")}</p>
      <p :for={directory <- get_in(@inventory, ["directories"]) || []} :if={directory["status"] == "unavailable"} class="text-sm text-warning wrap-anywhere">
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
          <% :sync -> %>{dgettext("admin", "Syncing skills from cloud…")}
          <% :delete -> %>{dgettext("admin", "Deleting %{count} selected skills…", count: @count)}
          <% :upload -> %>{dgettext("admin", "Uploading %{count} selected skills…", count: @count)}
        <% end %>
      </p>
      <.action_result :if={@result} result={@result} />
      <.control_feedback :if={@control_result} result={@control_result} />

      <div class="overflow-x-auto" role="region" aria-labelledby="host-skill-inventory-heading" tabindex="0">
        <.admin_data_grid id="host-installed-skills" data={@rows} class="w-full" aria-labelledby="host-skill-inventory-heading" compact hover pagination={false} keyword_field="query" filter_event="filter" filter_target={@myself}
          filter_values={%{"query" => @query, "status" => if(@status != "all", do: @status)}}>
          <:col :let={skill} label={dgettext("admin", "Select")} header={selection_header(assigns)} class="w-px">
            <input id={checkbox_id(skill)} type="checkbox" class="checkbox checkbox-sm"
              aria-label={dgettext("admin", "Select %{name} in %{path}", name: skill["name"], path: skill["path"])}
              checked={MapSet.member?(@selected, entry(skill))} disabled={@locked}
              phx-target={@myself} phx-click="toggle-entry" phx-value-path={skill["path"]} phx-value-name={skill["name"]} />
          </:col>
          <:col :let={skill} label={dgettext("admin", "Skill")} class="min-w-28 wrap-anywhere">
            {skill["name"]}
            <Backplane.Admin.SkillComponents.manual_only_badge :if={skill["disable_model_invocation"] == true} />
          </:col>
          <:col :let={skill} label={dgettext("admin", "Directory")} class="min-w-36 wrap-anywhere"><code>{skill["path"]}</code></:col>
          <:col :let={skill} label={dgettext("admin", "Sync status")} filter_field="status"
            filter_options={[%{value: "synced", label: dgettext("admin", "Synced")}, %{value: "local", label: dgettext("admin", "Local")}]}>
            {if skill["managed"], do: dgettext("admin", "Synced"), else: dgettext("admin", "Local")}
          </:col>
        </.admin_data_grid>
        <p :if={@rows == []} role="status" class="p-3 text-sm text-on-surface-variant">
          <%= cond do %>
            <% is_nil(@inventory) and not @online -> %>{dgettext("admin", "This Host Agent is offline. Installed skills will appear after it connects and reports its inventory.")}
            <% is_nil(@inventory) -> %>{dgettext("admin", "Waiting for a skill inventory from this Host Agent.")}
            <% @query == "" and @status == "all" -> %>{dgettext("admin", "No skills found in the scanned directories.")}
            <% true -> %>{dgettext("admin", "No installed skills match these filters.")}
          <% end %>
        </p>
      </div>
      <.pagination id="host-skill-inventory-pages" selected_count={@count} page={@page} page_size={@page_size} total={@total} target={@myself} />
      <.dm_modal :if={@confirmation} id="host-skill-delete-modal" phx-hook="OpenAIServiceModal"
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

  defp control_feedback(%{result: {:refresh, {:ok, _report}}} = assigns) do
    ~H"""
    <p role="status" id="host-skill-control-result" class="text-sm text-success">{dgettext("admin", "Installed skills refreshed.")}</p>
    """
  end

  defp control_feedback(%{result: {:sync, {:ok, counts}}} = assigns) do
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
      <strong>{if @action == :refresh, do: dgettext("common", "Refresh"), else: dgettext("admin", "Sync from cloud")}</strong> —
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
