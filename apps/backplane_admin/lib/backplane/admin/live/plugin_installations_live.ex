defmodule Backplane.Admin.PluginInstallationsLive do
  @moduledoc "Managed global plugin assignments and retained revocation receipts."
  use Backplane.Admin, :live_view
  import Backplane.Admin.Components.Pagination, only: [pagination: 1]

  alias Backplane.Admin.Components.GridQuery
  alias Backplane.Admin.PluginTablePage
  alias Backplane.{Clients, Plugins}
  alias Backplane.Plugins.{Installation, Installations, Revocation}

  @impl true
  def handle_params(params, _uri, socket) do
    scope =
      case Ecto.UUID.cast(params["plugin_id"]) do
        {:ok, id} -> [plugin_id: id]
        _ -> []
      end

    {:noreply,
     socket
     |> assign(
       current_path: "/plugins/installations",
       scope: scope,
       filters: %{},
       page: %{},
       modal: nil
     )
     |> reload()}
  end

  @impl true
  def handle_event("filter", params, socket) do
    filters = GridQuery.filters(params, ["q"], ["status"])

    {:noreply,
     socket |> assign(filters: filters, page: %{socket.assigns.page | page: 1}) |> paginate()}
  end

  def handle_event("page", %{"refresh" => "true"}, socket), do: {:noreply, reload(socket)}

  def handle_event("page", params, socket) do
    {:noreply,
     socket |> assign(page: PluginTablePage.request(socket.assigns.page, params)) |> paginate()}
  end

  def handle_event("cancel", _, socket), do: {:noreply, assign(socket, modal: nil)}

  def handle_event("add", _, socket), do: {:noreply, open(socket, :add, nil)}

  def handle_event(event, %{"id" => id}, socket) when event in ~w(toggle edit revoke) do
    case Enum.find(socket.assigns.page.rows, &(&1.id == id)) do
      %Installation{} = row ->
        case event do
          "edit" ->
            {:noreply, open(socket, :edit, row)}

          "revoke" ->
            {:noreply, open(socket, :revoke, row)}

          "toggle" ->
            finish(socket, update_assignment(row, row.desired_release_id, not row.enabled))
        end

      _ ->
        finish(socket, {:error, :stale_assignment})
    end
  end

  def handle_event("retire", _, %{assigns: %{modal: :revoke, editing: row}} = socket) do
    finish(socket, Installations.revoke(row.id, row.generation))
  end

  def handle_event("save", %{"assignment" => params}, socket) do
    assigns = socket.assigns

    result =
      with %{id: id, plugin_id: plugin} <-
             Enum.find(assigns.options, &(&1.id == params["release_id"])) do
        case assigns.modal do
          :edit ->
            update_assignment(assigns.editing, id, assigns.editing.enabled)

          :add ->
            target = params["target"]

            if List.keymember?(targets(), target, 0) do
              Plugins.set_desired(target, plugin, id, %{expected: :new})
            else
              {:error, :invalid_target}
            end
        end
      else
        _ -> {:error, :invalid_release}
      end

    finish(assign(socket, form: to_form(params, as: :assignment)), result)
  end

  defp update_assignment(row, release, enabled) do
    Plugins.set_desired(row.target, row.plugin_id, release, %{
      enabled: enabled,
      expected: {row.id, row.generation}
    })
  end

  defp finish(socket, {:ok, _}) do
    {:noreply,
     socket
     |> assign(modal: nil)
     |> reload()
     |> put_flash(
       :info,
       dgettext("admin", "Request saved. Check the target receipt for confirmation.")
     )}
  end

  defp finish(socket, {:error, reason}) do
    message =
      if reason == :stale_assignment,
        do: dgettext("admin", "Assignment already exists or changed. Refresh before editing."),
        else: dgettext("admin", "Choose an active client and a globally available release.")

    if socket.assigns.modal do
      {:noreply, assign(socket, error: message)}
    else
      {:noreply, socket |> reload() |> put_flash(:error, message)}
    end
  end

  defp open(socket, modal, row) do
    scope = if row, do: [plugin_id: row.plugin_id], else: socket.assigns.scope
    fields = if row, do: %{"release_id" => row.desired_release_id}, else: %{}

    assign(socket,
      editing: row,
      modal: modal,
      error: nil,
      form: to_form(fields, as: :assignment),
      targets: if(modal == :add, do: targets(), else: []),
      options: Installations.release_options(scope)
    )
  end

  defp targets do
    for client <- Clients.list_clients(),
        client.active,
        Clients.scope_matches?(client.scopes, "plugin::read"),
        Clients.scope_matches?(client.scopes, "plugin::install"),
        do: {"client:" <> client.id, client.name <> " · " <> client.id}
  end

  defp reload(socket) do
    scope = socket.assigns.scope
    rows = Installations.list(scope) ++ Installations.revocations(scope)
    names = Map.new(Plugins.list_plugins(), &{&1.id, &1.identity})
    socket |> assign(rows: rows, names: names) |> paginate()
  end

  defp paginate(socket) do
    %{filters: filters, names: names, rows: rows, page: request} = socket.assigns
    q = String.downcase(filters["q"] || "")
    statuses = GridQuery.enum_values(filters["status"])

    matching =
      Enum.filter(rows, fn row ->
        (statuses == [] or state(row) in statuses) and
          Enum.any?(
            [row.target, row.plugin_id, names[row.plugin_id] || "", row.id],
            &String.contains?(String.downcase(&1), q)
          )
      end)

    assign(socket, page: PluginTablePage.page(matching, request))
  end

  defp state(%Revocation{status: "pending", inserted_at: time}) do
    if DateTime.diff(DateTime.utc_now(), time, :day) >= 180,
      do: dgettext("admin", "Revocation expired"),
      else: dgettext("admin", "Revocation pending")
  end

  defp state(%Revocation{status: "superseded"}), do: dgettext("admin", "Superseded")
  defp state(%Revocation{}), do: dgettext("admin", "Revocation confirmed")
  defp state(%{reported_at: nil}), do: dgettext("admin", "No report")
  defp state(%{status: "failed"}), do: dgettext("admin", "Failed")
  defp state(%{status: "partial"}), do: dgettext("admin", "Partially available")
  defp state(%{generation: g, confirmed_generation: g}), do: dgettext("admin", "Applied")
  defp state(_), do: dgettext("admin", "Pending confirmation")

  defp last_report(%Revocation{status: s, updated_at: at}) when s in ~w(disabled absent), do: at
  defp last_report(%Revocation{}), do: nil
  defp last_report(row), do: row.reported_at

  defp freshness(row) do
    case last_report(row) do
      nil ->
        dgettext("admin", "Unknown")

      at ->
        if DateTime.diff(DateTime.utc_now(), at) > 900,
          do: dgettext("admin", "Offline or overdue"),
          else: dgettext("admin", "Recent report")
    end
  end

  defp actual_state(%{status: "absent"}), do: dgettext("admin", "Absent")
  defp actual_state(%Revocation{status: "disabled"}), do: enabled(false)
  defp actual_state(row), do: enabled(Map.get(row, :actual_enabled))

  defp enabled(true), do: dgettext("common", "Enabled")
  defp enabled(false), do: dgettext("common", "Disabled")
  defp enabled(nil), do: dgettext("admin", "Unknown")

  defp confirmation(%Revocation{status: status}) when status in ~w(disabled absent), do: status
  defp confirmation(%Revocation{}), do: "—"
  defp confirmation(%{confirmed_generation: g, generation: g}), do: "##{g}"
  defp confirmation(_), do: dgettext("admin", "Unconfirmed")

  defp release_options(options) do
    Enum.map(options, &{&1.id, Enum.join([&1.name, &1.version || "—", &1.id], " · ")})
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="min-w-0 space-y-6">
      <header>
        <h1 class="text-3xl font-bold">{dgettext("admin", "Plugin installations")}</h1>
        <p class="text-sm text-on-surface-variant">
          {dgettext("admin", "Receipts confirm local installation only. Runtime activation and native Git clients without reports remain unknown. Reports older than 15 minutes are overdue.")}
        </p>
        <.dm_link :if={@scope != []} patch={~p"/plugins/installations"}>
          {dgettext("admin", "View all installations")}
        </.dm_link>
      </header>
      <div class="min-w-0 overflow-x-auto">
        <.admin_data_grid id="managed-installations" data={@page.rows} hover server_page
          keyword_field="q" filter_event="filter" filter_values={@filters}>
          <:toolbar>
            <.dm_tooltip :let={attrs} content={dgettext("common", "Add")} position="bottom">
              <.dm_btn {attrs} id="add-assignment" type="button" size="sm" variant="primary"
                aria-label={dgettext("admin", "Add assignment")} aria-haspopup="dialog"
                phx-click={JS.push("add") |> JS.push_focus()}>
                <.dm_icon name="ui:add" class="h-4 w-4" />
              </.dm_btn>
            </.dm_tooltip>
          </:toolbar>
          <:col :let={row} label={dgettext("admin", "Plugin")}>
            <.dm_link :if={@names[row.plugin_id]} navigate={~p"/plugins/#{row.plugin_id}"}>{@names[row.plugin_id]}</.dm_link>
            <span :if={!@names[row.plugin_id]} class="font-mono text-xs">{row.plugin_id}</span>
          </:col>
          <:col :let={row} label={dgettext("admin", "Target")}><code>{row.target}</code></:col>
          <:col :let={row} label={dgettext("admin", "Status")} filter_field="status"
            filter_options={@rows |> Enum.map(&state/1) |> Enum.uniq() |> enum_options()}>
            <.dm_badge soft size="sm" variant="neutral">{state(row)}</.dm_badge>
          </:col>
          <:col :let={row} label={dgettext("admin", "Generation")}>{row.generation}</:col>
          <:col :let={row} label={dgettext("admin", "Confirmed")}>{confirmation(row)}</:col>
          <:col :let={row} label={dgettext("admin", "Desired release")}><code>{Map.get(row, :desired_release_id, "—")}</code></:col>
          <:col :let={row} label={dgettext("admin", "Desired state")}>{enabled(Map.get(row, :enabled, false))}</:col>
          <:col :let={row} label={dgettext("admin", "Actual release")}><code>{Map.get(row, :actual_release_id) || "—"}</code></:col>
          <:col :let={row} label={dgettext("admin", "Actual state")}>{actual_state(row)}</:col>
          <:col :let={row} label={dgettext("admin", "Components")}>
            <div :for={{name, result} <- Map.get(row, :components, %{})}>{name} · {result["status"]}</div>
          </:col>
          <:col :let={row} label={dgettext("admin", "Diagnostics")}>
            <div :for={issue <- Map.get(row, :diagnostics, [])}>{issue["message"]}</div>
          </:col>
          <:col :let={row} label={dgettext("admin", "Last report")}>{last_report(row) || "—"}</:col>
          <:col :let={row} label={dgettext("admin", "Connectivity")}>{freshness(row)}</:col>
          <:col :let={row} label={dgettext("admin", "Assignment")}><code>{row.id}</code></:col>
          <:col :let={row} label={dgettext("common", "Actions")} pin="right">
            <.actions :if={is_struct(row, Installation)} row={row} />
          </:col>
        </.admin_data_grid>
        <p :if={@rows == []}>{dgettext("admin", "No managed assignments yet. Use Add to select a client and release.")}</p>
        <p :if={@rows != [] and @page.rows == []}>{dgettext("admin", "No assignments match the current filters.")}</p>
      </div>
      <.pagination id="assignment-pagination" event="page" page={@page.page} page_size={@page.page_size} total={@page.total} />
      <.editor :if={@modal} {assigns} />
    </div>
    """
  end

  defp actions(assigns) do
    toggle =
      if assigns.row.enabled,
        do: {"toggle", dgettext("common", "Disable"), "ui:disable"},
        else: {"toggle", dgettext("common", "Enable"), "ui:enable"}

    assigns =
      assign(assigns,
        actions: [
          {"edit", dgettext("common", "Edit"), "ui:edit"},
          toggle,
          {"revoke", dgettext("admin", "Revoke"), "ui:trash"}
        ]
      )

    ~H"""
    <div class="flex justify-center gap-1">
      <.dm_tooltip :for={{event, label, icon} <- @actions} :let={attrs} content={label} position="bottom">
        <.dm_btn {attrs} id={"#{event}-#{@row.id}"} type="button" size="xs" shape="circle" variant="ghost"
          class={event == "revoke" && "text-error"} aria-label={"#{label} #{@row.target}"}
          phx-click={if event == "toggle", do: JS.push(event, value: %{id: @row.id}), else: JS.push(event, value: %{id: @row.id}) |> JS.push_focus()}>
          <.dm_icon name={icon} class="h-4 w-4" />
        </.dm_btn>
      </.dm_tooltip>
    </div>
    """
  end

  defp editor(assigns) do
    ~H"""
    <.dm_modal id="assignment-modal" size="lg" phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()}>
      <:title>{case @modal do
        :revoke -> dgettext("admin", "Revoke assignment")
        :edit -> dgettext("admin", "Edit assignment")
        :add -> dgettext("admin", "Add assignment")
      end}</:title>
      <:body>
        <p :if={@error} role="alert" class="text-error">{@error}</p>
        <.form for={@form} id="assignment-form" phx-submit={if @modal == :revoke, do: "retire", else: "save"} class="space-y-4">
          <p :if={@modal == :revoke} class="break-words">
            {dgettext("admin", "Ask %{target} to disable %{plugin} on its next managed poll? This retires the assignment. Existing sessions and local files are kept.", target: @editing.target, plugin: @names[@editing.plugin_id])}
          </p>
          <p :if={@modal != :revoke}>{dgettext("admin", "Only globally published releases can be assigned. Marketplace pins alone are insufficient.")}</p>
          <.dm_select :if={@modal == :add} field={@form[:target]} options={@targets} aria-required="true" autofocus
            label={dgettext("admin", "Client with read and install permissions")} prompt={dgettext("admin", "Choose a client")} />
          <.dm_select :if={@modal != :revoke} field={@form[:release_id]} options={release_options(@options)}
            label={dgettext("admin", "Global release")} aria-required="true" prompt={dgettext("admin", "Choose a release")} />
          <div class="flex gap-2">
            <.dm_btn type="submit" variant={if @modal == :revoke, do: "error", else: "primary"} phx-disable-with={dgettext("common", "Saving...")}>
              {if @modal == :revoke, do: dgettext("admin", "Revoke"), else: dgettext("common", "Save")}
            </.dm_btn>
            <.dm_btn type="button" variant="ghost" command="close" commandfor="assignment-modal">{dgettext("common", "Cancel")}</.dm_btn>
          </div>
        </.form>
      </:body>
    </.dm_modal>
    """
  end
end
