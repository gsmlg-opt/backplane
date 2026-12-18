defmodule Backplane.Admin.MonitorPlansLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.OutboundProxySelect

  alias Backplane.Monitor
  alias Backplane.Monitor.Plan
  alias Backplane.Settings.Credentials

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       current_path: "/system/monitor/plans",
       loading: true,
       editing: nil,
       form: nil,
       credentials: []
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(editing: nil, form: nil)
    |> load_plans()
  end

  defp apply_action(socket, :new, _params) do
    changeset = Plan.changeset(%Plan{}, %{})

    socket
    |> assign(
      editing: :new,
      form: plan_form(changeset),
      credentials: load_credentials()
    )
    |> load_plans()
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    case Monitor.get_plan(id) do
      nil ->
        socket
        |> put_flash(:error, dgettext("errors", "Plan not found"))
        |> push_patch(to: ~p"/system/monitor/plans")

      plan ->
        changeset = Plan.changeset(plan, %{})

        socket
        |> assign(
          editing: plan,
          form: plan_form(changeset),
          credentials: load_credentials()
        )
        |> load_plans()
    end
  end

  @impl true
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_event("refresh_grid", _params, socket), do: {:noreply, load_plans(socket)}

  def handle_event("toggle_active", %{"id" => id}, socket) do
    case Monitor.get_plan(id) do
      nil ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Plan not found"))}

      plan ->
        case Monitor.update_plan(plan, %{active: !plan.active}) do
          {:ok, _} ->
            Backplane.Admin.Audit.record("monitor_plan.toggle", "monitor_plan", plan.id)
            {:noreply, load_plans(socket)}

          {:error, _} ->
            {:noreply,
             put_flash(socket, :error, dgettext("errors", "Failed to toggle plan status"))}
        end
    end
  end

  def handle_event("save", %{"plan" => params}, socket) do
    case socket.assigns.editing do
      :new -> create_plan(socket, params)
      %Plan{} = plan -> update_plan(socket, plan, params)
    end
  end

  def handle_event("validate", %{"plan" => params}, socket) do
    changeset =
      case socket.assigns.editing do
        :new -> Plan.changeset(%Plan{}, params)
        %Plan{} = plan -> Plan.changeset(plan, params)
      end

    {:noreply, assign(socket, form: plan_form(Map.put(changeset, :action, :validate)))}
  end

  def handle_event("delete", %{"id" => id}, socket) do
    case Monitor.get_plan(id) do
      nil ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Plan not found"))}

      plan ->
        case Monitor.delete_plan(plan) do
          {:ok, _} ->
            Backplane.Admin.Audit.record("monitor_plan.delete", "monitor_plan", plan.id)

            {:noreply,
             socket
             |> put_flash(:info, dgettext("admin", "Plan %{name} deleted", name: plan.name))
             |> push_patch(to: ~p"/system/monitor/plans")}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, dgettext("errors", "Failed to delete plan"))}
        end
    end
  end

  defp create_plan(socket, params) do
    case Monitor.create_plan(params) do
      {:ok, plan} ->
        Backplane.Admin.Audit.record("monitor_plan.create", "monitor_plan", plan.id)

        {:noreply,
         socket
         |> put_flash(:info, dgettext("admin", "Plan %{name} created", name: plan.name))
         |> push_patch(to: ~p"/system/monitor/plans")}

      {:error, changeset} ->
        {:noreply, assign(socket, form: plan_form(changeset))}
    end
  end

  defp update_plan(socket, plan, params) do
    case Monitor.update_plan(plan, params) do
      {:ok, plan} ->
        Backplane.Admin.Audit.record("monitor_plan.update", "monitor_plan", plan.id)

        {:noreply,
         socket
         |> put_flash(:info, dgettext("admin", "Plan %{name} updated", name: plan.name))
         |> push_patch(to: ~p"/system/monitor/plans")}

      {:error, changeset} ->
        {:noreply, assign(socket, form: plan_form(changeset))}
    end
  end

  defp load_plans(socket) do
    plans =
      try do
        Monitor.list_plans()
      rescue
        _ -> []
      end

    assign(socket, loading: false, plans: plans)
  end

  defp load_credentials do
    try do
      Credentials.list()
      |> Enum.map(& &1.name)
      |> Enum.sort()
    rescue
      _ -> []
    end
  end

  defp plan_form(%Ecto.Changeset{} = changeset) do
    changeset
    |> changeset_params()
    |> to_form(
      as: :plan,
      errors: changeset_errors(changeset),
      action: changeset.action
    )
  end

  defp changeset_params(%Ecto.Changeset{data: data, changes: changes, params: params}) do
    data
    |> schema_fields()
    |> stringify_keys()
    |> Map.merge(stringify_keys(params || %{}))
    |> Map.merge(stringify_keys(changes))
  end

  defp schema_fields(%struct{} = data),
    do: Map.new(struct.__schema__(:fields), fn field -> {field, Map.get(data, field)} end)

  defp stringify_keys(params) do
    Map.new(params, fn {key, value} -> {to_string(key), value} end)
  end

  defp changeset_errors(%Ecto.Changeset{action: nil}), do: []
  defp changeset_errors(%Ecto.Changeset{errors: errors}), do: errors

  defp config_value(%Phoenix.HTML.Form{} = form, key) do
    case form[:config].value do
      %{} = config -> Map.get(config, key) || atom_config_value(config, key) || ""
      _ -> ""
    end
  end

  defp atom_config_value(config, key) do
    atom_key = String.to_existing_atom(key)
    Map.get(config, atom_key)
  rescue
    ArgumentError -> nil
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <div class="flex items-center justify-between mb-6">
        <h1 class="text-2xl font-bold">{dgettext("admin", "Plan Usage")}</h1>
        <.dm_btn patch={~p"/system/monitor/plans/new"} variant="primary" size="sm">{dgettext("admin", "New Plan")}</.dm_btn>
      </div>

      <.dm_card :if={@editing} variant="bordered" class="mb-6">
        <:title>
          {if @editing == :new,
            do: dgettext("admin", "New Plan"),
            else: dgettext("admin", "Edit Plan")}
        </:title>
        <.form for={@form} id="monitor-plan-form" phx-submit="save" phx-change="validate" class="space-y-4">
          <.dm_input
            id="plan-name"
            name="plan[name]"
            label={dgettext("common", "Name")}
            value={@form[:name].value}
            disabled={@editing != :new}
            placeholder="my-zai-plan"
          />
          <.form_error field={@form[:name]} />

          <div>
            <label class="block text-sm font-medium mb-1">{dgettext("admin", "Provider")}</label>
            <select
              id="plan-provider"
              name="plan[provider]"
              class="w-full rounded-lg border border-outline bg-surface-container px-3 py-2 text-sm text-on-surface"
            >
              <option value="">{dgettext("admin", "Select a provider...")}</option>
              <option
                :for={p <- Plan.providers()}
                value={p}
                selected={to_string(@form[:provider].value) == p}
              >
                {Plan.provider_label(p)}{unless Plan.provider_supported?(p),
                  do: " " <> dgettext("admin", "(Coming Soon)"),
                  else: ""}
              </option>
            </select>
          </div>
          <.form_error field={@form[:provider]} />

          <div>
            <label class="block text-sm font-medium mb-1">{dgettext("admin", "Credential")}</label>
            <select
              id="plan-credential"
              name="plan[credential_name]"
              class="w-full rounded-lg border border-outline bg-surface-container px-3 py-2 text-sm text-on-surface"
            >
              <option value="">{dgettext("admin", "Select a credential...")}</option>
              <option
                :for={cred <- @credentials}
                value={cred}
                selected={to_string(@form[:credential_name].value) == cred}
              >
                {cred}
              </option>
            </select>
            <p class="text-xs text-on-surface-variant mt-1">
              {dgettext(
                "admin",
                "The credential used to query usage. Claude Code plans can use a Claude OAuth credential or a Script credential."
              )}
            </p>
          </div>
          <.form_error field={@form[:credential_name]} />

          <.outbound_proxy_select field={@form[:outbound_proxy_id]} />

          <.dm_input
            id="plan-project"
            name="plan[config][project]"
            label={dgettext("admin", "Project")}
            value={config_value(@form, "project")}
            placeholder="projects/my-cloud-code-project"
          />

          <div class="flex gap-2">
            <.dm_btn type="submit" variant="primary">{dgettext("common", "Save")}</.dm_btn>
            <.dm_btn patch={~p"/system/monitor/plans"} class="no-underline">{dgettext("common", "Cancel")}</.dm_btn>
          </div>
        </.form>
      </.dm_card>

      <div :if={!@editing && @plans == []} class="text-on-surface-variant">
        {dgettext("admin", "No plans configured. Add a subscription plan to monitor its usage.")}
      </div>

      <.admin_data_grid :if={!@editing && @plans != []} id="monitor-plans-table" data={@plans} hover zebra>
        <:col :let={plan} label={dgettext("common", "Name")}>
          <div class="font-medium text-on-surface">{plan.name}</div>
        </:col>
        <:col :let={plan} label={dgettext("admin", "Provider")} filter_options={enum_options(Enum.map(Plan.providers(), &{&1, Plan.provider_label(&1)}))}>
          <div class="flex items-center gap-2">
            <.dm_badge data-grid-value={plan.provider} variant="info" size="sm">
              {Plan.provider_label(plan.provider)}
            </.dm_badge>
            <.dm_badge
              :if={!Plan.provider_supported?(plan.provider)}
              variant="warning"
              size="sm"
            >
              {dgettext("admin", "Coming Soon")}
            </.dm_badge>
          </div>
        </:col>
        <:col :let={plan} label={dgettext("admin", "Credential")}>
          <code class="text-xs font-mono">{plan.credential_name}</code>
        </:col>
        <:col :let={plan} label={dgettext("common", "Status")} filter_options={enum_options(:active)}>
          <.dm_badge data-grid-value={to_string(plan.active)}
            variant={if plan.active, do: "success", else: "error"}
            size="sm"
          >
            {if plan.active,
              do: dgettext("common", "Active"),
              else: dgettext("common", "Inactive")}
          </.dm_badge>
        </:col>
        <:col :let={plan} label={dgettext("admin", "Last Updated")}>
          <span class="text-xs text-on-surface-variant">
            <.local_time datetime={plan.updated_at} />
          </span>
        </:col>
        <:col :let={plan} label={dgettext("common", "Actions")}>
          <div class="flex items-center gap-1">
            <.dm_tooltip :let={tooltip_attrs} content={dgettext("common", "Edit")} position="bottom">
              <.dm_btn
                {tooltip_attrs}
                patch={~p"/system/monitor/plans/#{plan.id}/edit"}
                variant="outline"
                size="xs"
                shape="circle"
                aria-label={dgettext("admin", "Edit %{name}", name: plan.name)}
              >
                <.dm_icon name="ui:edit" class="h-4 w-4" />
                <span class="sr-only">{dgettext("common", "Edit")}</span>
              </.dm_btn>
            </.dm_tooltip>

            <.dm_tooltip :let={tooltip_attrs} content={
                if plan.active,
                  do: dgettext("admin", "Deactivate"),
                  else: dgettext("admin", "Activate")
              } position="bottom">
              <.dm_btn {tooltip_attrs}
                type="button"
                variant={if plan.active, do: "warning", else: "success"}
                size="xs"
                shape="circle"
                aria-label={
                  if plan.active,
                    do: dgettext("admin", "Deactivate %{name}", name: plan.name),
                    else: dgettext("admin", "Activate %{name}", name: plan.name)
                }
                phx-click="toggle_active"
                phx-value-id={plan.id}
              >
                <.dm_icon name={if plan.active, do: "ui:disable", else: "ui:enable"} class="h-4 w-4" />
                <span class="sr-only">
                  {if plan.active,
                    do: dgettext("admin", "Deactivate"),
                    else: dgettext("admin", "Activate")}
                </span>
              </.dm_btn>
            </.dm_tooltip>

            <.dm_tooltip :let={tooltip_attrs} content={dgettext("common", "Delete")} position="bottom">
              <.dm_btn {tooltip_attrs}
                type="button"
                variant="error"
                size="xs"
                shape="circle"
                aria-label={dgettext("admin", "Delete %{name}", name: plan.name)}
                confirm={dgettext("admin", "Delete plan %{name}? This cannot be undone.", name: plan.name)}
                phx-click="delete"
                phx-value-id={plan.id}
              >
                <.dm_icon name="ui:trash" class="h-4 w-4" />
                <span class="sr-only">{dgettext("common", "Delete")}</span>
              </.dm_btn>
            </.dm_tooltip>
          </div>
        </:col>
      </.admin_data_grid>
    </div>
    """
  end

  defp form_error(assigns) do
    ~H"""
    <div
      :for={msg <- Enum.map(@field.errors, &translate_error/1)}
      class="text-xs text-error mt-1"
    >
      {msg}
    </div>
    """
  end

  defp translate_error({msg, opts}) do
    Enum.reduce(opts, msg, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", fn _ -> to_string(value) end)
    end)
  end
end
