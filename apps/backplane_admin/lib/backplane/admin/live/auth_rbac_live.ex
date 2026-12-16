defmodule Backplane.Admin.AuthRbacLive do
  use Backplane.Admin, :live_view

  alias Backplane.Auth

  @default_role_name "default_user"

  defmodule TotpDialog do
    @moduledoc false
    @derive {Inspect, only: [:mode]}
    defstruct [:user, :enrollment_id, :secret, :error, :recovery_codes, mode: :totp]
  end

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       assignments: [],
       current_path: "/auth/rbac/users",
       page: page(:users),
       role_form: nil,
       roles: [],
       roles_by_user_id: %{},
       totp_enabled_user_ids: MapSet.new(),
       user_dialog: nil,
       users: []
     )}
  end

  @impl true
  def handle_params(_params, uri, socket) do
    action = socket.assigns.live_action

    {:noreply,
     socket
     |> close_user_dialog()
     |> assign(
       current_path: URI.parse(uri).path,
       page: page(action),
       role_form: nil
     )
     |> assign_action_data(action)}
  end

  @impl true
  def terminate({:shutdown, :left}, socket), do: cancel_totp_setup(socket.assigns.user_dialog)
  def terminate(_reason, _socket), do: :ok

  @impl true
  def handle_event("refresh_grid", _params, socket),
    do: {:noreply, assign_action_data(socket, socket.assigns.live_action)}

  def handle_event(
        "add-user",
        _params,
        %{assigns: %{live_action: :users, user_dialog: nil}} = socket
      ) do
    {:noreply,
     socket
     |> assign_action_data(:users)
     |> assign(user_dialog: %{mode: :add, form: user_form(%{})})}
  end

  def handle_event(
        "edit-user",
        %{"id" => id},
        %{assigns: %{live_action: :users, user_dialog: nil}} = socket
      ) do
    socket = assign_action_data(socket, :users)

    with {:ok, user} <- listed_user(socket, id) do
      role_ids = socket.assigns.roles_by_user_id |> Map.get(id, []) |> Enum.map(& &1.id)

      form = user_form(%{"email" => user.email, "name" => user.name, "role_ids" => role_ids})

      {:noreply,
       assign(socket,
         user_dialog: %{mode: :edit, user: user, role_ids: role_ids, form: form}
       )}
    else
      {:error, :not_found} -> {:noreply, user_not_found(socket)}
    end
  end

  def handle_event(
        "change-user-password",
        %{"id" => id},
        %{assigns: %{live_action: :users, user_dialog: nil}} = socket
      ) do
    with {:ok, user} <- listed_user(socket, id) do
      {:noreply,
       assign(socket, user_dialog: %{mode: :password, user: user, form: user_form(%{})})}
    else
      {:error, :not_found} -> {:noreply, user_not_found(socket)}
    end
  end

  def handle_event("cancel", _params, socket),
    do: {:noreply, socket |> close_user_dialog() |> assign(role_form: nil)}

  def handle_event(
        "setup-user-totp",
        %{"id" => id},
        %{assigns: %{live_action: :users, user_dialog: nil}} = socket
      ) do
    with {:ok, user} <- listed_user(socket, id),
         {:ok, enrollment} <- Auth.MFA.start_admin_enrollment(user) do
      dialog = %TotpDialog{user: user, enrollment_id: enrollment.id, secret: enrollment.secret}
      {:noreply, assign(socket, user_dialog: dialog)}
    else
      {:error, reason} -> {:noreply, fail_totp_setup(socket, reason)}
    end
  end

  def handle_event(
        "confirm-user-totp",
        %{"totp" => %{"code" => code}},
        %{assigns: %{user_dialog: %TotpDialog{user: user, enrollment_id: id} = dialog}} = socket
      )
      when is_binary(id) and is_binary(code) do
    case Auth.MFA.confirm_admin_enrollment(user, id, code) do
      {:ok, codes} ->
        Backplane.Admin.Audit.record("auth_user.enroll_totp", "auth_user", user.id)

        {:noreply,
         socket
         |> assign(user_dialog: %TotpDialog{user: user, recovery_codes: codes})
         |> assign_action_data(:users)}

      {:error, reason} when reason in [:invalid_code, :rate_limited] ->
        {:noreply, assign(socket, user_dialog: %{dialog | error: totp_setup_error(reason)})}

      {:error, reason} ->
        {:noreply, fail_totp_setup(socket, reason)}
    end
  end

  def handle_event(
        "create-user",
        %{"user" => params},
        %{assigns: %{user_dialog: %{mode: :add}}} = socket
      )
      when is_map(params) do
    attrs = Map.take(params, ~w(email name))
    role_ids = Map.get(params, "role_ids", [])

    case Auth.Accounts.create_user_with_password(attrs, params["password"], role_ids) do
      {:ok, user} ->
        record_user_change("auth_user.create", "user.created", user)
        {:noreply, finish_user_change(socket, dgettext("user", "Auth user created."))}

      {:error, %Ecto.Changeset{errors: errors}} ->
        {:noreply, show_user_errors(socket, params, errors)}
    end
  end

  def handle_event(
        "save-user",
        %{"user" => params},
        %{assigns: %{user_dialog: %{mode: :edit, user: user, role_ids: initial_role_ids}}} =
          socket
      )
      when is_map(params) do
    attrs = Map.take(params, ~w(email name))
    role_ids = Map.get(params, "role_ids", [])

    case Auth.Accounts.update_user(user, attrs, role_ids, initial_role_ids) do
      {:ok, user} ->
        record_user_change("auth_user.update", "user.updated", user)
        {:noreply, finish_user_change(socket, dgettext("user", "Auth user updated."))}

      {:error, %Ecto.Changeset{errors: errors}} ->
        {:noreply, show_user_errors(socket, params, errors)}

      {:error, :stale_user} ->
        error =
          dgettext(
            "errors",
            "This user changed while you were editing. Reopen the form to review the latest details."
          )

        {:noreply, show_user_errors(socket, params, base: {error, []})}

      {:error, :not_found} ->
        {:noreply, user_not_found(socket)}
    end
  end

  def handle_event(
        "save-user-password",
        %{"user" => params},
        %{assigns: %{user_dialog: %{mode: :password, user: user}}} = socket
      )
      when is_map(params) do
    case Auth.Accounts.set_password(user, params["password"]) do
      {:ok, _credential} ->
        record_user_change("auth_user.change_password", "user.password_changed", user)
        {:noreply, finish_user_change(socket, dgettext("user", "Password changed."))}

      {:error, %Ecto.Changeset{errors: errors}} ->
        {:noreply, show_user_errors(socket, %{}, errors)}

      {:error, :not_found} ->
        {:noreply, user_not_found(socket)}
    end
  end

  def handle_event("disable-user", %{"id" => id}, socket) do
    with user when not is_nil(user) <- Auth.Accounts.get_user(id),
         {:ok, _user} <- Auth.Accounts.disable_user(user, admin_actor()) do
      Backplane.Admin.Audit.record("auth_user.disable", "auth_user", user.id)

      {:noreply,
       socket
       |> put_flash(:info, dgettext("user", "Auth user disabled."))
       |> assign_action_data(socket.assigns.live_action)}
    else
      _error ->
        {:noreply, put_flash(socket, :error, dgettext("errors", "Auth user was not found."))}
    end
  end

  def handle_event("add-role", _params, %{assigns: %{live_action: :roles}} = socket) do
    {:noreply, assign(socket, role_form: to_form(%{}, as: :role))}
  end

  def handle_event(
        "create-role",
        %{"role" => params},
        %{assigns: %{live_action: :roles, role_form: %Phoenix.HTML.Form{}}} = socket
      )
      when is_map(params) do
    attrs = Map.take(params, ~w(name label))

    case Auth.RBAC.create_role(attrs) do
      {:ok, role} ->
        Backplane.Admin.Audit.record("auth_role.create", "auth_role", role.id)

        Auth.Audit.record(
          "role.created",
          admin_actor(),
          %{target_type: "auth_role", target_id: role.id, metadata: %{"role" => role.name}}
        )

        {:noreply,
         socket
         |> assign(role_form: nil)
         |> put_flash(:info, dgettext("user", "RBAC role created."))
         |> assign_action_data(:roles)}

      {:error, %Ecto.Changeset{errors: errors}} ->
        values = Map.filter(attrs, fn {_key, value} -> is_binary(value) end)
        form = to_form(values, as: :role, errors: errors, action: :validate)
        {:noreply, assign(socket, role_form: form)}
    end
  end

  def handle_event(event, _params, socket)
      when event in [
             "add-user",
             "edit-user",
             "change-user-password",
             "setup-user-totp",
             "confirm-user-totp",
             "create-user",
             "save-user",
             "save-user-password",
             "add-role",
             "create-role"
           ],
      do: {:noreply, socket}

  def handle_event("assign-role", %{"assignment" => params}, socket) do
    with user when not is_nil(user) <- Auth.Accounts.get_user(Map.get(params, "user_id", "")),
         role when not is_nil(role) <- get_role_by_id(Map.get(params, "role_id", "")),
         {:ok, _user_role} <- Auth.RBAC.assign_user_role(user, role) do
      Backplane.Admin.Audit.record("auth_user.assign_role", "auth_user", user.id)

      Auth.Audit.record(
        "role.assigned",
        %{actor_type: "admin_ui", actor_id: "backplane_admin"},
        %{
          target_type: "auth_user",
          target_id: user.id,
          metadata: %{"role" => role.name, "email" => user.email}
        }
      )

      {:noreply,
       socket
       |> put_flash(:info, dgettext("user", "RBAC role assigned."))
       |> assign_action_data(socket.assigns.live_action)}
    else
      _error ->
        {:noreply,
         put_flash(socket, :error, dgettext("errors", "RBAC role could not be assigned."))}
    end
  end

  defp admin_actor, do: %{actor_type: "admin_ui", actor_id: "backplane_admin"}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-4">
      <header class="flex flex-wrap items-start justify-between gap-3">
        <div>
          <h1 class="text-2xl font-bold">{@page.title}</h1>
          <p class="mt-1 text-sm text-on-surface-variant">{@page.description}</p>
        </div>
        <.dm_btn
          :if={@live_action == :users}
          id="add-auth-user"
          type="button"
          variant="primary"
          aria-haspopup="dialog"
          phx-click={JS.push("add-user") |> JS.push_focus()}
        >
          {dgettext("common", "Add")}
        </.dm_btn>
        <.dm_btn
          :if={@live_action == :roles}
          id="add-auth-role"
          type="button"
          variant="primary"
          aria-haspopup="dialog"
          phx-click={JS.push("add-role") |> JS.push_focus()}
        >
          {dgettext("common", "Add")}
        </.dm_btn>
      </header>

      <div :if={@live_action == :users} class="overflow-x-auto">
        <.admin_data_grid id="auth-user-table" data={@users} hover zebra>
          <:caption :if={@users == []} class="caption-bottom px-4 py-6 text-sm text-on-surface-variant">
            {dgettext("user", "No local Auth users. Select Add to create one.")}
          </:caption>
          <:col :let={user} label={dgettext("user", "Username")}>
            <span class="font-medium break-words">{user.name || dgettext("common", "None")}</span>
          </:col>
          <:col :let={user} label={dgettext("user", "Email")}>
            <span class="break-all">{user.email}</span>
          </:col>
          <:col :let={user} label={dgettext("user", "Roles")}>
            <% user_roles = Map.get(@roles_by_user_id, user.id, []) %>
            <div class="flex flex-wrap gap-1">
              <.dm_badge :if={user_roles == []} variant="neutral" size="sm">
                {dgettext("user", "default user")}
              </.dm_badge>
              <.dm_badge :for={role <- user_roles} variant="neutral" size="sm">
                {role.label || role.name}
              </.dm_badge>
            </div>
          </:col>
          <:col :let={user} label={dgettext("common", "Status")} filter_options={enum_options(:active)}>
            <.dm_badge data-grid-value={to_string(user.active)} variant={if user.active, do: "success", else: "error"}>
              {if user.active, do: dgettext("common", "Active"), else: dgettext("common", "Inactive")}
            </.dm_badge>
          </:col>
          <:col :let={user} label={dgettext("user", "2FA (TOTP)")} filter_options={enum_options([{true, dgettext("common", "Enabled")}, {false, dgettext("user", "Not enabled")}])}>
            <% enabled? = MapSet.member?(@totp_enabled_user_ids, user.id) %>
            <span id={"auth-user-totp-#{user.id}"}>
              <.dm_badge data-grid-value={to_string(enabled?)} variant={if enabled?, do: "success", else: "neutral"}>
                {if enabled?, do: dgettext("common", "Enabled"), else: dgettext("user", "Not enabled")}
              </.dm_badge>
            </span>
          </:col>
          <:col :let={user} label={dgettext("user", "Last Login")}>
            <span class="text-sm text-on-surface-variant">{format_datetime(user.last_login_at)}</span>
          </:col>
          <:col :let={user} label={dgettext("common", "Actions")}>
            <div class="flex items-center gap-1">
              <.dm_tooltip
                :let={tooltip_attrs}
                id={"edit-auth-user-#{user.id}"}
                content={dgettext("common", "Edit")}
                position="bottom"
              >
                <.dm_btn
                  {tooltip_attrs}
                  id={"edit-auth-user-#{user.id}"}
                  type="button"
                  variant="outline"
                  size="xs"
                  shape="circle"
                  aria-haspopup="dialog"
                  aria-label={dgettext("user", "Edit %{email}", email: user.email)}
                  phx-click={JS.push("edit-user", value: %{id: user.id}) |> JS.push_focus()}
                >
                  <.dm_mdi name="pencil" class="h-4 w-4" aria-hidden="true" />
                </.dm_btn>
              </.dm_tooltip>
              <.dm_tooltip
                :let={tooltip_attrs}
                id={"change-auth-user-password-#{user.id}"}
                content={dgettext("user", "Change password")}
                position="bottom"
              >
                <.dm_btn
                  {tooltip_attrs}
                  id={"change-auth-user-password-#{user.id}"}
                  type="button"
                  variant="outline"
                  size="xs"
                  shape="circle"
                  aria-haspopup="dialog"
                  aria-label={dgettext("user", "Change password for %{email}", email: user.email)}
                  phx-click={JS.push("change-user-password", value: %{id: user.id}) |> JS.push_focus()}
                >
                  <.dm_mdi name="key" class="h-4 w-4" aria-hidden="true" />
                </.dm_btn>
              </.dm_tooltip>
              <.dm_tooltip
                :if={user.active and not MapSet.member?(@totp_enabled_user_ids, user.id)}
                :let={tooltip_attrs}
                id={"setup-auth-user-totp-#{user.id}"}
                content={dgettext("user", "Set up TOTP")}
                position="bottom"
              >
                <.dm_btn
                  {tooltip_attrs}
                  id={"setup-auth-user-totp-#{user.id}"}
                  type="button"
                  variant="outline"
                  size="xs"
                  shape="circle"
                  aria-haspopup="dialog"
                  aria-label={dgettext("user", "Set up TOTP for %{email}", email: user.email)}
                  phx-click={JS.push("setup-user-totp", value: %{id: user.id}) |> JS.push_focus()}
                >
                  <.dm_mdi name="shield-key" class="h-4 w-4" aria-hidden="true" />
                </.dm_btn>
              </.dm_tooltip>
              <.dm_tooltip
                :if={user.active}
                :let={tooltip_attrs}
                id={"disable-auth-user-#{user.id}"}
                content={dgettext("common", "Disable")}
                position="bottom"
              >
                <.dm_btn
                  {tooltip_attrs}
                  id={"disable-auth-user-#{user.id}"}
                  type="button"
                  variant="error"
                  size="xs"
                  shape="circle"
                  aria-label={dgettext("user", "Disable Auth user %{email}", email: user.email)}
                  phx-click="disable-user"
                  phx-value-id={user.id}
                  data-confirm={dgettext("user", "Disable Auth user %{email}?", email: user.email)}
                >
                  <.dm_mdi name="pause" class="h-4 w-4" aria-hidden="true" />
                </.dm_btn>
              </.dm_tooltip>
            </div>
          </:col>
        </.admin_data_grid>
      </div>

      <.dm_modal
        :if={@user_dialog && @user_dialog.mode != :totp}
        id="auth-user-modal"
        phx-hook="OpenAIServiceModal"
        phx-remove={JS.dispatch("click", to: "#auth-user-modal .dialog-close") |> JS.pop_focus()}
      >
        <:title>{user_dialog_title(@user_dialog.mode)}</:title>
        <:body>
          <% %{mode: mode, form: form} = @user_dialog %>
          <.dm_form
            for={form}
            id={if mode == :password, do: "auth-user-password-form", else: "auth-user-form"}
            phx-submit={user_submit_event(mode)}
            class="space-y-4"
          >
            <p :if={mode == :password} class="break-all text-sm text-on-surface-variant">
              {@user_dialog.user.email}
            </p>
            <p
              :if={error = user_dialog_error(form)}
              role="alert"
              class="text-sm text-error"
            >
              {error}
            </p>
            <.dm_input
              :if={mode != :password}
              field={form[:email]}
              type="email"
              label={dgettext("user", "Email")}
              autocomplete="email"
              maxlength="254"
              required
              autofocus
            />
            <.dm_input
              :if={mode != :password}
              field={form[:name]}
              label={dgettext("user", "Username")}
              autocomplete="off"
              maxlength="255"
              required
            />
            <.dm_input
              :if={mode != :edit}
              field={form[:password]}
              type="password"
              value=""
              label={
                if mode == :password,
                  do: dgettext("user", "New password"),
                  else: dgettext("user", "Password")
              }
              autocomplete="new-password"
              helper={dgettext("user", "At least 8 characters and at most 72 bytes.")}
              minlength="8"
              phx-patch-focused
              autofocus={mode == :password}
              required
            />
            <div :if={mode != :password} class="space-y-1">
              <% options = user_role_options(@roles) %>
              <.dm_input
                field={form[:role_ids]}
                type="checkbox_group"
                label={dgettext("user", "Roles")}
                options={options}
                helper={dgettext("user", "The default user role applies when no role is selected.")}
              />
              <.link
                :if={options == []}
                navigate={~p"/auth/rbac/roles"}
                class="link link-primary text-sm"
              >
                {dgettext("user", "Manage roles")}
              </.link>
            </div>
            <div class="flex justify-end gap-2">
              <.dm_btn
                id="cancel-auth-user"
                type="button"
                variant="ghost"
                command="close"
                commandfor="auth-user-modal"
              >
                {dgettext("common", "Cancel")}
              </.dm_btn>
              <.dm_btn native_submit variant="primary" phx-disable-with={dgettext("common", "Saving...")}>
                {dgettext("common", "Save")}
              </.dm_btn>
            </div>
          </.dm_form>
        </:body>
      </.dm_modal>

      <.totp_dialog :if={@user_dialog && @user_dialog.mode == :totp} dialog={@user_dialog} />

      <div :if={@live_action == :roles} class="overflow-x-auto">
        <.admin_data_grid id="auth-role-table" data={@roles} hover zebra>
          <:caption :if={@roles == []} class="caption-bottom px-4 py-6 text-sm text-on-surface-variant">
            {dgettext("user", "No RBAC roles configured. Select Add to create one.")}
          </:caption>
          <:col :let={role} label={dgettext("user", "Role")}>
            <div class="font-medium">{role.label || "—"}</div>
          </:col>
          <:col :let={role} label={dgettext("common", "Name")}>
            <code class="break-all text-xs text-on-surface-variant">{role.name}</code>
          </:col>
          <:col :let={role} label={dgettext("common", "Type")} filter_options={enum_options([{true, dgettext("user", "System")}, {false, dgettext("user", "Custom")}])}>
            <.dm_badge soft size="sm" data-grid-value={to_string(role.system)} variant={if role.system, do: "info", else: "neutral"}>
              {if role.system, do: dgettext("user", "System"), else: dgettext("user", "Custom")}
            </.dm_badge>
          </:col>
          <:col :if={Enum.any?(@roles, &(&1.role_scopes != []))} :let={role} label={dgettext("user", "Configured Scopes")}>
            <div class="flex flex-wrap gap-1">
              <.dm_badge :for={scope <- role_scope_names(role)} variant="neutral" size="sm">
                {scope}
              </.dm_badge>
              <span :if={role_scope_names(role) == []} class="text-sm text-on-surface-variant">
                {dgettext("common", "None")}
              </span>
            </div>
          </:col>
        </.admin_data_grid>
      </div>

      <.dm_modal
        :if={@role_form}
        id="auth-role-modal"
        phx-hook="OpenAIServiceModal"
        phx-remove={JS.dispatch("click", to: "#auth-role-modal .dialog-close") |> JS.pop_focus()}
      >
        <:title>{dgettext("user", "Add Role")}</:title>
        <:body>
          <.dm_form for={@role_form} id="auth-role-form" phx-submit="create-role" class="space-y-4">
            <.dm_input
              field={@role_form[:name]}
              label={dgettext("common", "Name")}
              maxlength="255"
              autofocus
              required
            />
            <.dm_input field={@role_form[:label]} label={dgettext("user", "Label")} maxlength="255" />
            <div class="flex justify-end gap-2">
              <.dm_btn
                id="cancel-auth-role"
                type="button"
                variant="ghost"
                command="close"
                commandfor="auth-role-modal"
              >
                {dgettext("common", "Cancel")}
              </.dm_btn>
              <.dm_btn native_submit variant="primary" phx-disable-with={dgettext("common", "Saving...")}>
                {dgettext("common", "Save")}
              </.dm_btn>
            </div>
          </.dm_form>
        </:body>
      </.dm_modal>

      <.dm_card :if={@live_action == :assignments} variant="bordered">
        <:title>{dgettext("user", "Assignments")}</:title>
        <form
          id="auth-assignment-form"
          phx-submit="assign-role"
          class="mb-4 grid gap-3 md:grid-cols-3"
        >
          <select
            class="rounded-md border border-outline bg-surface px-3 py-2 text-sm"
            name="assignment[user_id]"
            required
          >
            <option value="">{dgettext("user", "Select user")}</option>
            <option :for={user <- @users} value={user.id}>{user.email}</option>
          </select>
          <select
            class="rounded-md border border-outline bg-surface px-3 py-2 text-sm"
            name="assignment[role_id]"
            required
          >
            <option value="">{dgettext("user", "Select role")}</option>
            <option :for={{label, id} <- user_role_options(@roles)} value={id}>{label}</option>
          </select>
          <div>
            <.dm_btn type="submit" variant="primary" size="sm">{dgettext("user", "Assign Role")}</.dm_btn>
          </div>
        </form>

        <div :if={@assignments == []} class="py-8 text-center text-on-surface-variant">
          {dgettext("user", "No role assignments configured.")}
        </div>

        <.admin_data_grid :if={@assignments != []} id="auth-assignment-table" data={@assignments} hover zebra>
          <:col :let={assignment} label={dgettext("user", "User")}>
            <div class="font-medium">{assignment.user.name || assignment.user.email}</div>
            <code class="text-xs text-on-surface-variant">{assignment.user.email}</code>
          </:col>
          <:col :let={assignment} label={dgettext("user", "Role")}>
            <div class="font-medium">{assignment.role.label || assignment.role.name}</div>
            <code class="text-xs text-on-surface-variant">{assignment.role.name}</code>
          </:col>
          <:col :let={assignment} label={dgettext("user", "Configured Scopes")}>
            <div class="flex flex-wrap gap-1">
              <.dm_badge :for={scope <- role_scope_names(assignment.role)} variant="neutral" size="sm">
                {scope}
              </.dm_badge>
            </div>
          </:col>
        </.admin_data_grid>
      </.dm_card>
    </div>
    """
  end

  attr(:dialog, :any, required: true)

  defp totp_dialog(assigns) do
    ~H"""
    <.dm_modal id="auth-user-totp-modal" phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()}>
      <:title>
        {if @dialog.recovery_codes,
          do: dgettext("user", "Save recovery codes"),
          else: dgettext("user", "Set up TOTP")}
      </:title>
      <:body>
        <div class="space-y-4">
          <p class="break-all text-sm text-on-surface-variant">{@dialog.user.email}</p>
          <%= if @dialog.recovery_codes do %>
            <p>{dgettext("user", "TOTP is enabled. Give these one-time recovery codes to the account owner. They are shown only here.")}</p>
            <ul
              id="auth-user-totp-recovery-codes"
              class="grid gap-2 rounded-lg bg-surface-container-high p-4 font-mono text-sm sm:grid-cols-2"
            >
              <li :for={code <- @dialog.recovery_codes} class="break-all select-all">{code}</li>
            </ul>
            <div class="flex justify-end">
              <.dm_btn
                id="done-auth-user-totp"
                type="button"
                variant="primary"
                command="close"
                commandfor="auth-user-totp-modal"
                phx-mounted={JS.focus()}
              >
                {dgettext("common", "Done")}
              </.dm_btn>
            </div>
          <% else %>
            <p>{dgettext("user", "Scan the QR code with the user's authenticator app or enter the setup key manually.")}</p>
            <img
              src={Auth.TOTPSetup.qr_data_uri(@dialog.user.email, @dialog.secret)}
              width="220"
              height="220"
              class="h-auto max-w-full rounded"
              alt={dgettext("user", "Authenticator setup QR code")}
            />
            <dl>
              <dt class="text-sm text-on-surface-variant">{dgettext("user", "Setup key")}</dt>
              <dd><code class="break-all select-all">{@dialog.secret}</code></dd>
            </dl>
            <.dm_form for={%{}} id="auth-user-totp-form" phx-submit="confirm-user-totp" class="space-y-4">
              <.dm_input
                id="auth-user-totp-code"
                name="totp[code]"
                label={dgettext("user", "Authenticator code")}
                value=""
                errors={List.wrap(@dialog.error)}
                inputmode="numeric"
                autocomplete="one-time-code"
                pattern="[0-9]{6}"
                maxlength="6"
                phx-patch-focused
                required
                autofocus
              />
              <div class="flex justify-end gap-2">
                <.dm_btn
                  id="cancel-auth-user-totp"
                  type="button"
                  variant="ghost"
                  command="close"
                  commandfor="auth-user-totp-modal"
                >
                  {dgettext("common", "Cancel")}
                </.dm_btn>
                <.dm_btn native_submit variant="primary" phx-disable-with={dgettext("common", "Saving...")}>
                  {dgettext("user", "Confirm authenticator")}
                </.dm_btn>
              </div>
            </.dm_form>
          <% end %>
        </div>
      </:body>
    </.dm_modal>
    """
  end

  defp assign_action_data(socket, :users) do
    users = Auth.Accounts.list_users()
    roles_by_user_id = Enum.group_by(Auth.RBAC.list_user_roles(), & &1.user_id, & &1.role)

    assign(socket,
      assignments: [],
      roles: Auth.RBAC.list_roles(),
      roles_by_user_id: roles_by_user_id,
      totp_enabled_user_ids: Auth.MFA.enabled_user_ids(Enum.map(users, & &1.id)),
      users: users
    )
  end

  defp assign_action_data(socket, :roles) do
    assign(socket,
      assignments: [],
      roles: Auth.RBAC.list_roles(),
      users: []
    )
  end

  defp assign_action_data(socket, :assignments) do
    assignments = Auth.RBAC.list_user_roles()

    assign(socket,
      assignments: assignments,
      roles: Auth.RBAC.list_roles(),
      users: Auth.Accounts.list_users()
    )
  end

  defp page(:users) do
    %{
      title: dgettext("user", "RBAC Users"),
      description: dgettext("user", "Manage accounts and roles for the public Backplane service.")
    }
  end

  defp page(:roles) do
    %{
      title: dgettext("user", "RBAC Roles"),
      description:
        dgettext(
          "user",
          "Roles group user accounts. All roles allow access to the same resources."
        )
    }
  end

  defp page(:assignments) do
    %{
      title: dgettext("user", "Role Assignments"),
      description: dgettext("user", "Manage the roles assigned to each user.")
    }
  end

  defp listed_user(socket, id) do
    case Enum.find(socket.assigns.users, &(&1.id == id)) do
      nil -> {:error, :not_found}
      user -> {:ok, user}
    end
  end

  defp user_not_found(socket) do
    socket
    |> assign(user_dialog: nil)
    |> put_flash(:error, dgettext("errors", "Auth user was not found."))
    |> assign_action_data(:users)
  end

  defp close_user_dialog(socket) do
    cancel_totp_setup(socket.assigns.user_dialog)
    assign(socket, user_dialog: nil)
  end

  defp cancel_totp_setup(%TotpDialog{user: user, enrollment_id: id}) when is_binary(id) do
    case Auth.MFA.cancel_admin_enrollment(user, id) do
      {:ok, :ok} -> :ok
      {:error, reason} when reason in [:not_found, :inactive, :invalid_enrollment] -> :ok
    end
  end

  defp cancel_totp_setup(_dialog), do: :ok

  defp fail_totp_setup(socket, reason) do
    socket
    |> close_user_dialog()
    |> put_flash(:error, totp_setup_error(reason))
    |> assign_action_data(:users)
  end

  defp totp_setup_error(:already_enrolled),
    do: dgettext("errors", "This user already has TOTP enabled.")

  defp totp_setup_error(:enrollment_in_progress),
    do: dgettext("errors", "TOTP setup is already in progress for this user.")

  defp totp_setup_error(:inactive),
    do: dgettext("errors", "TOTP setup requires an active account.")

  defp totp_setup_error(:not_found),
    do: dgettext("errors", "Auth user was not found.")

  defp totp_setup_error(:invalid_enrollment),
    do: dgettext("errors", "This TOTP setup is no longer valid. Start setup again.")

  defp totp_setup_error(:invalid_code),
    do: dgettext("errors", "Enter a valid six-digit code from the authenticator app.")

  defp totp_setup_error(:rate_limited),
    do: dgettext("errors", "Too many attempts. Try again shortly.")

  defp totp_setup_error(_reason),
    do: dgettext("errors", "TOTP setup could not be completed.")

  defp user_role_options(roles) do
    for role <- roles, role.name != @default_role_name, do: {role.label || role.name, role.id}
  end

  defp user_dialog_title(:add), do: dgettext("user", "Add User")
  defp user_dialog_title(:edit), do: dgettext("user", "Edit User")
  defp user_dialog_title(:password), do: dgettext("user", "Change Password")

  defp user_submit_event(:add), do: "create-user"
  defp user_submit_event(:edit), do: "save-user"
  defp user_submit_event(:password), do: "save-user-password"

  defp user_form(values, errors \\ []) do
    to_form(values, as: :user, errors: errors, action: if(errors != [], do: :validate))
  end

  defp user_dialog_error(form) do
    case Keyword.get(form.errors, :base) do
      {message, _} ->
        message

      nil ->
        if Enum.any?(form.errors, fn {field, _} ->
             field not in [:email, :name, :password, :role_ids]
           end),
           do: dgettext("errors", "Could not save user changes.")
    end
  end

  defp show_user_errors(socket, params, errors) do
    values =
      params
      |> Map.take(~w(email name))
      |> Map.filter(fn {_key, value} -> is_binary(value) end)

    values =
      case params["role_ids"] do
        ids when is_list(ids) -> Map.put(values, "role_ids", ids)
        _ -> values
      end

    dialog = %{socket.assigns.user_dialog | form: user_form(values, errors)}
    assign(socket, user_dialog: dialog)
  end

  defp record_user_change(action, event_type, user) do
    Backplane.Admin.Audit.record(action, "auth_user", user.id)

    Auth.Audit.record(event_type, admin_actor(), %{
      target_type: "auth_user",
      target_id: user.id,
      metadata: %{"email" => user.email}
    })
  end

  defp finish_user_change(socket, message) do
    socket
    |> assign(user_dialog: nil)
    |> put_flash(:info, message)
    |> assign_action_data(:users)
  end

  defp role_scope_names(role) do
    role.role_scopes
    |> Enum.map(& &1.scope_name)
    |> Enum.sort()
  end

  defp get_role_by_id(id) when is_binary(id) do
    Auth.RBAC.list_roles()
    |> Enum.find(&(&1.id == id))
  end

  defp format_datetime(nil), do: dgettext("common", "Never")

  defp format_datetime(%DateTime{} = datetime),
    do: Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S UTC")
end
