defmodule Backplane.Admin.AuthOAuthLive do
  use Backplane.Admin, :live_view

  alias Backplane.Auth
  alias Backplane.Auth.DynamicRegistration
  alias Backplane.Oauth.Client, as: ProtocolClient

  @client_pages [:clients, :client_new, :client_edit, :profile_edit]
  @client_modes ~w(dynamic pkce secret)

  defmodule ClientSecret do
    @moduledoc false
    @derive {Inspect, only: [:name]}
    defstruct [:name, :secret]
  end

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       client_dialog: nil,
       client_rows: [],
       client_secret: nil,
       current_path: "/auth/overview",
       issuer: nil,
       overview_stats: [],
       page: page(:overview),
       provider_metadata: [],
       scopes: [],
       sessions: [],
       tokens: [],
       users_by_id: %{}
     )}
  end

  @impl true
  def handle_params(params, uri, socket) do
    action = socket.assigns.live_action

    socket =
      socket
      |> assign(current_path: URI.parse(uri).path, issuer: oauth_issuer(), page: page(action))
      |> assign_action_data(action)

    case client_dialog(action, params) do
      {:ok, dialog} ->
        {:noreply,
         assign(socket,
           client_secret: if(action == :clients, do: socket.assigns.client_secret),
           client_dialog: dialog
         )}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, client_error_message(reason))
         |> push_navigate(to: ~p"/auth/oauth/clients")}
    end
  end

  @impl true
  def handle_event("refresh_grid", _params, socket),
    do: {:noreply, assign_action_data(socket, socket.assigns.live_action)}

  def handle_event(
        "validate-client",
        %{"client" => %{"mode" => mode} = params},
        %{assigns: %{live_action: :client_new, client_dialog: dialog}} = socket
      )
      when mode in @client_modes do
    values = Map.merge(dialog.form.params, client_form_values(params))
    {:noreply, assign(socket, client_dialog: new_client_dialog(mode, values))}
  end

  def handle_event(
        "save-client",
        %{"client" => params},
        %{assigns: %{client_dialog: %{target: target, mode: mode} = dialog}} = socket
      )
      when is_map(params) do
    mode = if is_nil(target), do: Map.get(params, "mode", mode), else: mode

    case save_client(target, mode, params) do
      {:ok, message, secret} ->
        {:noreply,
         socket
         |> put_flash(:info, message)
         |> assign(client_secret: secret)
         |> push_patch(to: ~p"/auth/oauth/clients")}

      {:error, reason} ->
        values = Map.merge(dialog.form.params, client_form_values(params))
        mode = if mode in @client_modes, do: mode, else: dialog.mode

        form =
          to_form(Map.put(values, "mode", mode),
            as: :client,
            errors: client_form_errors(reason),
            action: :validate
          )

        {:noreply, assign(socket, client_dialog: %{dialog | form: form, mode: mode})}
    end
  end

  def handle_event("cancel", _params, %{assigns: %{live_action: action}} = socket)
      when action in @client_pages,
      do: {:noreply, push_patch(socket, to: ~p"/auth/oauth/clients")}

  def handle_event("dismiss-client-secret", _params, socket),
    do: {:noreply, assign(socket, client_secret: nil)}

  def handle_event(event, _params, socket)
      when event in ["validate-client", "save-client", "cancel"],
      do: {:noreply, socket}

  def handle_event("disable-client", %{"id" => id}, socket) do
    with %{name: name} = client <- Auth.OAuth.get_client(id),
         {:ok, _client} <- Auth.OAuth.disable_client(client) do
      Backplane.Admin.Audit.record("oauth_client.disable", "oauth_client", client.id)

      Auth.Audit.record(
        "client.disabled",
        %{actor_type: "admin_ui", actor_id: "backplane_admin"},
        %{
          target_type: "oauth_client",
          target_id: id,
          metadata: %{"client_name" => name}
        }
      )

      {:noreply,
       socket
       |> put_flash(:info, dgettext("user", "OAuth client disabled."))
       |> assign_action_data(socket.assigns.live_action)}
    else
      _error ->
        {:noreply, put_flash(socket, :error, dgettext("user", "OAuth client was not found."))}
    end
  end

  def handle_event("disable-client-profile", %{"id" => id}, socket) do
    with %{name: name} = profile <- DynamicRegistration.get_profile(id),
         {:ok, _profile} <- DynamicRegistration.disable_profile(profile) do
      record_client_change("oauth_client_profile.disable", "client_profile.disabled", profile,
        target_type: "oauth_client_profile"
      )

      {:noreply,
       socket
       |> put_flash(
         :info,
         dgettext("user", "Dynamic registration disabled for %{name}.", name: name)
       )
       |> assign_action_data(socket.assigns.live_action)}
    else
      _error ->
        {:noreply,
         put_flash(socket, :error, dgettext("user", "Registration profile was not found."))}
    end
  end

  def handle_event("rotate-client-secret", %{"id" => id}, socket) do
    with %{name: name, confidential: true} = client <- Auth.OAuth.get_client(id),
         true <- static_client?(client),
         {:ok, %{client: rotated, secret: secret}} <- Auth.OAuth.rotate_client_secret(client) do
      Backplane.Admin.Audit.record("oauth_client.rotate_secret", "oauth_client", rotated.id)

      Auth.Audit.record(
        "client.secret_rotated",
        %{actor_type: "admin_ui", actor_id: "backplane_admin"},
        %{
          target_type: "oauth_client",
          target_id: id,
          metadata: %{"client_name" => name}
        }
      )

      {:noreply,
       socket
       |> put_flash(:info, dgettext("user", "OAuth client secret rotated."))
       |> assign(:client_secret, %ClientSecret{name: rotated.name, secret: secret})
       |> assign_action_data(socket.assigns.live_action)}
    else
      _error ->
        {:noreply,
         put_flash(socket, :error, dgettext("user", "OAuth client secret could not be rotated."))}
    end
  end

  def handle_event("create-scope", %{"scope" => params}, socket) do
    case Auth.OAuth.create_scope(scope_attrs(params)) do
      {:ok, scope} ->
        Backplane.Admin.Audit.record("oauth_scope.create", "oauth_scope", scope.id)

        Auth.Audit.record(
          "scope.created",
          %{actor_type: "admin_ui", actor_id: "backplane_admin"},
          %{
            target_type: "oauth_scope",
            target_id: scope.id,
            metadata: %{"scope" => scope.name}
          }
        )

        {:noreply,
         socket
         |> put_flash(:info, dgettext("user", "OAuth scope created."))
         |> assign_action_data(socket.assigns.live_action)}

      {:error, _changeset} ->
        {:noreply,
         put_flash(socket, :error, dgettext("user", "OAuth scope could not be created."))}
    end
  end

  def handle_event("revoke-token", %{"id" => id}, socket) do
    case Auth.Tokens.revoke_token_by_id(id) do
      {:ok, _token} ->
        Backplane.Admin.Audit.record("oauth_token.revoke", "oauth_token", id)

        Auth.Audit.record(
          "token.revoked",
          %{actor_type: "admin_ui", actor_id: "backplane_admin"},
          %{
            target_type: "oauth_token",
            target_id: id
          }
        )

        {:noreply,
         socket
         |> put_flash(:info, dgettext("user", "OAuth token revoked."))
         |> assign_action_data(socket.assigns.live_action)}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, dgettext("user", "OAuth token was not found."))}
    end
  end

  def handle_event("revoke-session", %{"id" => id}, socket) do
    case Auth.Accounts.revoke_session_by_id(id, admin_actor()) do
      {:ok, _session} ->
        Backplane.Admin.Audit.record("auth_session.revoke", "auth_session", id)

        {:noreply,
         socket
         |> put_flash(:info, dgettext("user", "Auth session revoked."))
         |> assign_action_data(socket.assigns.live_action)}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, dgettext("user", "Auth session was not found."))}
    end
  end

  defp https_required_message,
    do: dgettext("user", "OAuth protected resources require an HTTPS API origin.")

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
          :if={client_page?(@live_action)}
          id="add-oauth-client"
          patch={~p"/auth/oauth/clients/new"}
          variant="primary"
          aria-haspopup="dialog"
          phx-click={JS.push_focus()}
        >
          {dgettext("common", "Add")}
        </.dm_btn>
      </header>

      <.dm_card :if={!client_page?(@live_action)} variant="bordered">
        <:title>{dgettext("user", "Authorization Server")}</:title>
        <div class="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
          <div>
            <div class="text-xs font-medium uppercase text-on-surface-variant">{dgettext("admin", "Issuer")}</div>
            <code class="mt-1 block break-all text-sm">{@issuer}</code>
          </div>
          <div>
            <div class="text-xs font-medium uppercase text-on-surface-variant">{dgettext("admin", "Authorize")}</div>
            <code class="mt-1 block break-all text-sm">/oauth/authorize</code>
          </div>
          <div>
            <div class="text-xs font-medium uppercase text-on-surface-variant">{dgettext("admin", "Token")}</div>
            <code class="mt-1 block break-all text-sm">/oauth/token</code>
          </div>
          <div>
            <div class="text-xs font-medium uppercase text-on-surface-variant">{dgettext("admin", "JWKS")}</div>
            <code class="mt-1 block break-all text-sm">/oauth/jwks</code>
          </div>
        </div>
      </.dm_card>

      <.dm_card :if={@live_action == :overview} variant="bordered">
        <:title>{dgettext("user", "Auth Inventory")}</:title>
        <div class="grid gap-3 md:grid-cols-4">
          <div
            :for={stat <- @overview_stats}
            class="rounded-md border border-outline-variant p-3"
          >
            <div class="text-xs font-medium uppercase text-on-surface-variant">{stat.label}</div>
            <div class="mt-1 text-2xl font-semibold">{stat.value}</div>
            <div class="mt-1 text-xs text-on-surface-variant">{stat.note}</div>
          </div>
        </div>
      </.dm_card>

      <.dm_card :if={@live_action == :providers} variant="bordered">
        <:title>{dgettext("user", "Backplane OAuth Provider")}</:title>
        <.dm_btn navigate={~p"/auth/federation"} variant="outline" size="sm" class="mb-4">
          {dgettext("navigation", "Sign-in Providers")}
        </.dm_btn>
        <.admin_data_grid id="auth-provider-metadata-table" data={@provider_metadata} hover zebra>
          <:col :let={item} label={dgettext("user", "Capability")}>
            <div class="font-medium">{item.name}</div>
          </:col>
          <:col :let={item} label={dgettext("common", "Value")}>
            <code class="break-all text-xs text-on-surface-variant">{item.value}</code>
          </:col>
          <:col :let={item} label={dgettext("common", "Status")} filter_options={enum_options([dgettext("common", "Active"), dgettext("common", "Enabled")])}>
            <.dm_badge variant={item.variant}>{item.status}</.dm_badge>
          </:col>
        </.admin_data_grid>
      </.dm_card>

      <.client_table :if={client_page?(@live_action)} rows={@client_rows} secret={@client_secret} />
      <.client_modal :if={@client_dialog} dialog={@client_dialog} />

      <.dm_card :if={@live_action == :client_policies} variant="bordered">
        <:title>{dgettext("navigation", "Client Policies")}</:title>
        <.admin_data_grid id="client-policy-table" data={client_policies()} hover zebra>
          <:col :let={policy} label={dgettext("user", "Policy")}>
            <div class="font-medium">{policy.name}</div>
          </:col>
          <:col :let={policy} label={dgettext("user", "Enforcement")}>{policy.enforcement}</:col>
          <:col :let={policy} label={dgettext("common", "Status")}>
            <.dm_badge variant={policy.variant}>{policy.status}</.dm_badge>
          </:col>
        </.admin_data_grid>
      </.dm_card>

      <.dm_card :if={@live_action == :tokens} variant="bordered">
        <:title>{dgettext("user", "Issued Tokens")}</:title>
        <div :if={@tokens == []} class="py-8 text-center text-on-surface-variant">
          {dgettext("user", "No OAuth tokens issued.")}
        </div>

        <.admin_data_grid :if={@tokens != []} id="oauth-token-table" data={@tokens} hover zebra>
          <:col :let={token} label={dgettext("user", "Token ID")}>
            <code class="break-all text-xs">{token.id}</code>
          </:col>
          <:col :let={token} label={dgettext("common", "Type")} filter_options={enum_options(Enum.uniq(Enum.map(@tokens, & &1.type)))}>
            {token.type}
          </:col>
          <:col :let={token} label={dgettext("user", "Client")}>
            <span>{client_name(token)}</span>
          </:col>
          <:col :let={token} label={dgettext("user", "Subject")}>
            <span>{subject_label(token, @users_by_id)}</span>
          </:col>
          <:col :let={token} label={dgettext("user", "Scopes")}>
            <span class="text-sm">{token.scope}</span>
          </:col>
          <:col :let={token} label={dgettext("common", "Status")} filter_options={enum_options(Enum.map(~w(Active Revoked Expired Unknown), &{&1, status_label(&1)}))}>
            <.dm_badge data-grid-value={token_status(token)} variant={token_status_variant(token)}>{status_label(token_status(token))}</.dm_badge>
          </:col>
          <:col :let={token} label={dgettext("user", "Expires")}>
            <span class="text-sm text-on-surface-variant">{format_unix(token.expires_at)}</span>
          </:col>
          <:col :let={token} label={dgettext("common", "Actions")}>
            <.dm_btn
              :if={token_status(token) == "Active"}
              type="button"
              variant="error"
              size="xs"
              phx-click="revoke-token"
              phx-value-id={token.id}
              data-confirm={dgettext("user", "Revoke this OAuth token?")}
            >
              {dgettext("user", "Revoke")}
            </.dm_btn>
            <span :if={token_status(token) != "Active"} class="text-sm text-on-surface-variant">
              {status_label(token_status(token))}
            </span>
          </:col>
        </.admin_data_grid>
      </.dm_card>

      <.dm_card :if={@live_action == :tokens} variant="bordered">
        <:title>{dgettext("user", "Browser Sessions")}</:title>
        <div :if={@sessions == []} class="py-8 text-center text-on-surface-variant">
          {dgettext("user", "No browser Auth sessions.")}
        </div>

        <.admin_data_grid :if={@sessions != []} id="auth-session-table" data={@sessions} hover zebra>
          <:col :let={session} label={dgettext("user", "Session ID")}>
            <code class="break-all text-xs">{session.id}</code>
          </:col>
          <:col :let={session} label={dgettext("user", "User")}>
            <div class="font-medium">{session.user.name || "—"}</div>
          </:col>
          <:col :let={session} label={dgettext("user", "Email")}>
            <code class="break-all text-xs text-on-surface-variant">{session.user.email}</code>
          </:col>
          <:col :let={session} label={dgettext("common", "Status")} filter_options={enum_options(Enum.map(~w(Active Revoked Expired Unknown), &{&1, status_label(&1)}))}>
            <.dm_badge data-grid-value={session_status(session)} variant={session_status_variant(session)}>{status_label(session_status(session))}</.dm_badge>
          </:col>
          <:col :let={session} label={dgettext("user", "Expires")}>
            <span class="text-sm text-on-surface-variant">{format_datetime(session.expires_at)}</span>
          </:col>
          <:col :let={session} label={dgettext("common", "Actions")}>
            <.dm_btn
              :if={session_status(session) == "Active"}
              type="button"
              variant="error"
              size="xs"
              phx-click="revoke-session"
              phx-value-id={session.id}
              data-confirm={dgettext("user", "Revoke this Auth session?")}
            >
              {dgettext("user", "Revoke")}
            </.dm_btn>
            <span :if={session_status(session) != "Active"} class="text-sm text-on-surface-variant">
              {status_label(session_status(session))}
            </span>
          </:col>
        </.admin_data_grid>
      </.dm_card>

      <.dm_card :if={@live_action == :scopes} variant="bordered">
        <:title>{dgettext("user", "Scope Catalog")}</:title>
        <form id="oauth-scope-form" phx-submit="create-scope" class="mb-4 grid gap-3 md:grid-cols-4">
          <input
            class="rounded-md border border-outline bg-surface px-3 py-2 text-sm"
            name="scope[name]"
            placeholder="scope:name"
            required
          />
          <input
            class="rounded-md border border-outline bg-surface px-3 py-2 text-sm md:col-span-2"
            name="scope[label]"
            placeholder={dgettext("admin", "Display label")}
          />
          <label class="flex items-center gap-2 text-sm">
            <input type="hidden" name="scope[public]" value="false" />
            <input type="checkbox" name="scope[public]" value="true" checked />
            {dgettext("user", "Public")}
          </label>
          <div class="md:col-span-4">
            <.dm_btn type="submit" variant="primary" size="sm">{dgettext("user", "Create Scope")}</.dm_btn>
          </div>
        </form>

        <div :if={@scopes == []} class="py-8 text-center text-on-surface-variant">
          {dgettext("user", "No OAuth scopes configured.")}
        </div>

        <.admin_data_grid :if={@scopes != []} id="oauth-scope-table" data={@scopes} hover zebra>
          <:col :let={scope} label={dgettext("user", "Scope")}>
            <code>{scope.name}</code>
          </:col>
          <:col :let={scope} label={dgettext("common", "Label")}>{scope.label || scope.name}</:col>
          <:col :let={scope} label={dgettext("user", "Visibility")} filter_options={enum_options([{true, dgettext("user", "Public")}, {false, dgettext("user", "Private")}])}>
            <.dm_badge data-grid-value={to_string(scope.public)} variant={if scope.public, do: "success", else: "warning"}>
              {if scope.public,
                do: dgettext("user", "Public"),
                else: dgettext("user", "Private")}
            </.dm_badge>
          </:col>
        </.admin_data_grid>
      </.dm_card>

      <.dm_card :if={@live_action == :protocol_support} variant="bordered">
        <:title>{dgettext("navigation", "Protocol Support")}</:title>
        <.admin_data_grid id="protocol-support-table" data={protocol_capabilities()} hover zebra>
          <:col :let={capability} label={dgettext("user", "Capability")}>
            <div class="font-medium">{capability.name}</div>
          </:col>
          <:col :let={capability} label={dgettext("user", "Backplane Behavior")}>{capability.behavior}</:col>
          <:col :let={capability} label={dgettext("common", "Status")} filter_options={enum_options([dgettext("common", "Enabled"), dgettext("common", "Disabled")])}>
            <.dm_badge variant={capability.variant}>{capability.status}</.dm_badge>
          </:col>
        </.admin_data_grid>
      </.dm_card>
    </div>
    """
  end

  attr(:rows, :list, required: true)
  attr(:secret, :any, default: nil)

  defp client_table(assigns) do
    ~H"""
    <div :if={@secret} id="oauth-client-secret" class="space-y-2 rounded-md border border-outline-variant bg-surface-container-high p-4">
      <div class="flex items-start justify-between gap-3">
        <div>
          <p class="font-medium">{dgettext("user", "Client secret for %{name}", name: @secret.name)}</p>
          <p class="text-sm text-on-surface-variant">{dgettext("user", "Copy this secret now. It is shown only here.")}</p>
        </div>
        <.dm_btn type="button" size="sm" variant="ghost" phx-click="dismiss-client-secret">
          {dgettext("common", "Dismiss")}
        </.dm_btn>
      </div>
      <code class="block break-all text-sm">{@secret.secret}</code>
    </div>

    <div class="overflow-x-auto">
      <.admin_data_grid id="oauth-client-table" data={@rows} hover zebra>
        <:caption :if={@rows == []} class="caption-bottom px-4 py-6 text-sm text-on-surface-variant">
          {dgettext("user", "No OAuth clients configured. Select Add to create one.")}
        </:caption>
        <:col :let={row} label={dgettext("user", "Client")}>
          <div class="font-medium">{row.name}</div>
        </:col>
        <:col :let={row} label={dgettext("user", "Client ID")}>
          <code class="break-all text-xs text-on-surface-variant">{row.protocol_id || "—"}</code>
        </:col>
        <:col :let={row} label={dgettext("common", "Type")} filter_options={enum_options(Enum.map(client_modes() ++ ~w(dcr cimd), &{&1, client_mode_label(&1)}))}>
          <.dm_badge soft size="sm" data-grid-value={row.mode} variant="neutral">{client_mode_label(row.mode)}</.dm_badge>
        </:col>
        <:col :let={row} label={dgettext("admin", "PKCE")} filter_options={enum_options(:enabled)}>
          <.dm_badge :if={row.kind == :client and is_boolean(row.pkce)} data-grid-value={to_string(row.pkce)} variant={if row.pkce, do: "success", else: "neutral"} size="sm" soft>
            {if row.pkce, do: dgettext("common", "Enabled"), else: dgettext("common", "Disabled")}
          </.dm_badge>
          <span :if={row.kind == :profile or not is_boolean(row.pkce)}>—</span>
        </:col>
        <:col :let={row} label={dgettext("common", "Status")} filter_options={enum_options(:enabled)}>
          <.dm_badge soft size="sm" data-grid-value={to_string(row.enabled)} variant={if row.enabled, do: "success", else: "error"}>
            {if row.enabled, do: dgettext("common", "Enabled"), else: dgettext("common", "Disabled")}
          </.dm_badge>
        </:col>
        <:col :let={row} label={dgettext("user", "Redirect URIs")}>
          <code
            :for={uri <- row.redirect_uris}
            class="block break-all text-xs text-on-surface-variant"
          >
            {uri}
          </code>
          <span :if={row.mode == "dynamic"} class="text-sm text-on-surface-variant">
            {dgettext("user", "Provided at registration")}
          </span>
        </:col>
        <:col :let={row} label={dgettext("user", "Scopes")}>
          <div class="flex flex-wrap gap-1">
            <.dm_badge :for={scope <- row.scopes} variant="neutral" size="sm">{scope}</.dm_badge>
          </div>
        </:col>
        <:col :let={row} label={dgettext("user", "Resources")}>
          <div class="flex flex-wrap gap-1">
            <.dm_badge
              :for={resource <- row.resources}
              variant={resource_variant(resource)}
              size="sm"
            >
              {resource_label(resource)}
            </.dm_badge>
            <.dm_badge :if={row.resources == []} variant="neutral" size="sm">
              {dgettext("user", "Identity only")}
            </.dm_badge>
          </div>
        </:col>
        <:col :let={row} label={dgettext("common", "Actions")}>
          <div class="flex flex-wrap gap-1">
            <.dm_tooltip
              :if={row.mode != "cimd"}
              :let={attrs}
              id={client_edit_button_id(row)}
              content={dgettext("common", "Edit")}
              position="bottom"
            >
              <.dm_btn
                {attrs}
                id={client_edit_button_id(row)}
                patch={client_edit_path(row)}
                phx-click={JS.push_focus()}
                variant="outline"
                size="xs"
                shape="circle"
                aria-label={dgettext("user", "Edit OAuth client %{name}", name: row.name)}
                aria-haspopup="dialog"
              >
                <.dm_mdi name="pencil" class="h-4 w-4" aria-hidden="true" />
                <span class="sr-only">{dgettext("common", "Edit")}</span>
              </.dm_btn>
            </.dm_tooltip>
            <.dm_tooltip
              :if={row.mode == "secret"}
              :let={attrs}
              id={"rotate-oauth-client-secret-#{row.id}"}
              content={dgettext("user", "Rotate secret")}
              position="bottom"
            >
              <.dm_btn
                {attrs}
                id={"rotate-oauth-client-secret-#{row.id}"}
                type="button"
                variant="outline"
                size="xs"
                shape="circle"
                aria-label={dgettext("user", "Rotate secret for %{name}", name: row.name)}
                phx-click="rotate-client-secret"
                phx-value-id={row.id}
                data-confirm={dgettext("user", "Rotate secret for %{name}?", name: row.name)}
              >
                <.dm_mdi name="refresh" class="h-4 w-4" aria-hidden="true" />
              </.dm_btn>
            </.dm_tooltip>
            <.dm_tooltip
              :if={row.enabled}
              :let={attrs}
              id={"disable-oauth-#{row.kind}-#{row.id}"}
              content={dgettext("common", "Disable")}
              position="bottom"
            >
              <.dm_btn
                {attrs}
                id={"disable-oauth-#{row.kind}-#{row.id}"}
                type="button"
                variant="error"
                size="xs"
                shape="circle"
                aria-label={dgettext("user", "Disable %{name}", name: row.name)}
                phx-click={if row.kind == :profile, do: "disable-client-profile", else: "disable-client"}
                phx-value-id={row.id}
                data-confirm={dgettext("user", "Disable %{name}?", name: row.name)}
              >
                <.dm_mdi name="pause" class="h-4 w-4" aria-hidden="true" />
              </.dm_btn>
            </.dm_tooltip>
          </div>
        </:col>
      </.admin_data_grid>
    </div>
    """
  end

  attr(:dialog, :map, required: true)

  defp client_modal(assigns) do
    ~H"""
    <.dm_modal id="oauth-client-modal" size="lg" phx-hook="OpenAIServiceModal" phx-remove={JS.pop_focus()}>
      <:title>
        {if @dialog.target,
          do: dgettext("user", "Edit OAuth Client"),
          else: dgettext("user", "Add OAuth Client")}
      </:title>
      <:body>
        <.dm_form for={@dialog.form} id="oauth-client-form" phx-submit="save-client" class="space-y-4">
          <p :for={{:base, {error, _}} <- @dialog.form.errors} role="alert" class="text-sm text-error">
            {error}
          </p>
          <.dm_select
            :if={!@dialog.target}
            field={@dialog.form[:mode]}
            id="oauth-client-mode"
            label={dgettext("user", "Registration mode")}
            options={Enum.map(client_modes(), &{&1, client_mode_label(&1)})}
            phx-change="validate-client"
          />
          <.dm_input
            field={@dialog.form[:name]}
            label={dgettext("user", "Client name")}
            readonly={@dialog.mode == "dcr"}
            autofocus={@dialog.mode != "dcr"}
            required
          />
          <p :if={@dialog.mode == "dynamic"} class="text-sm text-on-surface-variant">
            {dgettext("user", "The app registers with this client name and supplies its redirect URIs. Review the registered client before granting access to resources.")}
          </p>
          <.dm_checkbox
            :if={match?({:profile, _}, @dialog.target)}
            id="oauth-client-profile-enabled"
            name="client[enabled]"
            value="true"
            label={dgettext("common", "Enabled")}
            checked={truthy?(@dialog.form[:enabled].value)}
          />
          <div :if={@dialog.mode != "dynamic"} class="space-y-4">
            <.dm_input
              field={@dialog.form[:client_id]}
              label={dgettext("user", "Client ID")}
              helper={if !@dialog.target, do: dgettext("user", "Leave empty to generate an ID.")}
              readonly={not is_nil(@dialog.target)}
              autocomplete="off"
            />
            <.dm_textarea
              field={@dialog.form[:redirect_uris]}
              label={dgettext("user", "Redirect URIs")}
              helper={dgettext("user", "Enter one exact redirect URI per line.")}
              readonly={@dialog.mode == "dcr"}
              required={is_nil(@dialog.target)}
            />
            <.dm_input
              :if={@dialog.mode == "secret"}
              field={@dialog.form[:client_secret]}
              type="password"
              label={dgettext("user", "Client secret")}
              helper={
                if @dialog.target,
                  do: dgettext("user", "Leave empty to keep the current secret."),
                  else: dgettext("user", "Leave empty to generate a secret.")
              }
              value=""
              autocomplete="new-password"
              phx-patch-focused
            />
            <.dm_input
              field={@dialog.form[:scopes]}
              label={dgettext("user", "Allowed scopes")}
              helper={dgettext("user", "Separate scope names with spaces.")}
            />
            <fieldset>
              <legend class="mb-2 font-medium">{dgettext("user", "Allowed resources")}</legend>
              <div class="flex flex-wrap gap-4">
                <.dm_checkbox
                  :for={resource <- Auth.Resources.keys()}
                  id={"oauth-client-resource-#{resource}"}
                  name={"client[resources][#{resource}]"}
                  value="true"
                  label={resource_form_label(resource)}
                  checked={resource in selected_resources(@dialog.form[:resources].value)}
                />
              </div>
              <p :for={{:resources, {error, _}} <- @dialog.form.errors} role="alert" class="mt-2 text-sm text-error">
                {error}
              </p>
            </fieldset>
          </div>
          <div class="flex justify-end gap-2">
            <.dm_btn
              id="cancel-oauth-client"
              type="button"
              variant="ghost"
              command="close"
              commandfor="oauth-client-modal"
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
    """
  end

  defp assign_action_data(socket, action) do
    assign(socket,
      client_rows: client_rows(action),
      overview_stats: overview_stats(),
      provider_metadata: provider_metadata(oauth_issuer()),
      scopes: scopes(action),
      sessions: sessions(action),
      tokens: tokens(action),
      users_by_id: users_by_id(action)
    )
  end

  defp client_page?(action), do: action in @client_pages
  defp client_modes, do: @client_modes

  defp client_rows(action) when action in @client_pages do
    rows = Enum.map(Auth.OAuth.list_clients(), &client_row/1)
    profiles = Enum.map(DynamicRegistration.list_profiles(), &profile_row/1)
    Enum.sort_by(rows ++ profiles, &String.downcase(&1.name || ""))
  end

  defp client_rows(_action), do: []

  defp client_row(client) do
    %{
      kind: :client,
      id: client.id,
      protocol_id: ProtocolClient.protocol_id(client),
      name: client.name,
      mode: client_mode(client),
      pkce: client.pkce,
      enabled: not Auth.OAuth.client_disabled?(client),
      scopes: scope_names(client.authorized_scopes),
      redirect_uris: client.redirect_uris,
      resources: Auth.OAuth.client_resources(client)
    }
  end

  defp profile_row(profile) do
    %{
      kind: :profile,
      id: profile.id,
      protocol_id: nil,
      name: profile.name,
      mode: "dynamic",
      pkce: false,
      enabled: profile.enabled,
      scopes: [],
      redirect_uris: [],
      resources: []
    }
  end

  defp client_edit_path(%{kind: :client, id: id}), do: ~p"/auth/oauth/clients/#{id}/edit"

  defp client_edit_path(%{kind: :profile, id: id}),
    do: ~p"/auth/oauth/clients/profiles/#{id}/edit"

  defp client_edit_button_id(%{kind: :client, id: id}), do: "edit-oauth-client-#{id}"
  defp client_edit_button_id(%{kind: :profile, id: id}), do: "edit-oauth-client-profile-#{id}"

  defp client_dialog(:client_new, _params), do: {:ok, new_client_dialog("pkce", %{})}

  defp client_dialog(:client_edit, %{"id" => id}) do
    case Auth.OAuth.get_client(id) do
      nil ->
        {:error, :not_found}

      %{registration_source: "cimd"} ->
        {:error, :managed_client}

      client ->
        values = %{
          "name" => client.name,
          "client_id" => ProtocolClient.protocol_id(client),
          "redirect_uris" => Enum.join(client.redirect_uris, "\n"),
          "scopes" => Enum.join(scope_names(client.authorized_scopes), " "),
          "resources" => Map.new(Auth.OAuth.client_resources(client), &{to_string(&1), true})
        }

        {:ok, make_client_dialog({:client, id}, client_mode(client), values)}
    end
  end

  defp client_dialog(:profile_edit, %{"id" => id}) do
    case DynamicRegistration.get_profile(id) do
      nil ->
        {:error, :not_found}

      profile ->
        values = %{"name" => profile.name, "enabled" => profile.enabled}
        {:ok, make_client_dialog({:profile, id}, "dynamic", values)}
    end
  end

  defp client_dialog(_action, _params), do: {:ok, nil}

  defp new_client_dialog(mode, values), do: make_client_dialog(nil, mode, values)

  defp make_client_dialog(target, mode, values) do
    %{target: target, mode: mode, form: to_form(Map.put(values, "mode", mode), as: :client)}
  end

  defp client_mode(%{registration_source: "cimd"}), do: "cimd"

  defp client_mode(client) do
    cond do
      Map.has_key?(client.metadata || %{}, "dcr_profile_id") -> "dcr"
      client.confidential -> "secret"
      true -> "pkce"
    end
  end

  defp static_client?(client), do: client_mode(client) in ["pkce", "secret"]

  defp client_mode_label("dynamic"), do: dgettext("user", "Dynamic registration")
  defp client_mode_label("dcr"), do: dgettext("user", "Dynamically registered")
  defp client_mode_label("cimd"), do: dgettext("user", "Client ID metadata document")
  defp client_mode_label("pkce"), do: dgettext("user", "Client ID + PKCE")
  defp client_mode_label("secret"), do: dgettext("user", "Client ID + Secret")

  defp save_client(nil, "dynamic", params) do
    with {:ok, profile} <- DynamicRegistration.create_profile(%{name: params["name"]}) do
      record_client_change("oauth_client_profile.create", "client_profile.created", profile,
        target_type: "oauth_client_profile"
      )

      {:ok, dgettext("user", "Dynamic registration profile created."), nil}
    end
  end

  defp save_client(nil, mode, params) when mode in ["pkce", "secret"] do
    attrs =
      params
      |> client_attrs(mode)
      |> Map.put(:client_id, params["client_id"])
      |> Map.put(:confidential, mode == "secret")

    with true <- attrs.redirect_uris != [],
         {:ok, result} <- Auth.OAuth.create_client(attrs) do
      case result do
        %{client: client, secret: secret} ->
          displayed =
            if blank_value?(params["client_secret"]),
              do: %ClientSecret{name: client.name, secret: secret}

          created_client(client, displayed)

        client ->
          created_client(client, nil)
      end
    else
      false -> {:error, :redirect_required}
      {:error, reason} -> {:error, reason}
    end
  end

  defp save_client({:client, id}, mode, params) do
    with client when not is_nil(client) <- Auth.OAuth.get_client(id),
         {:ok, updated} <- Auth.OAuth.update_client(client, client_attrs(params, mode)) do
      {:ok, record_client_update(client, updated), nil}
    else
      nil -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp save_client({:profile, id}, "dynamic", params) do
    attrs = Map.take(params, ~w(name enabled))

    with profile when not is_nil(profile) <- DynamicRegistration.get_profile(id),
         {:ok, updated} <- DynamicRegistration.update_profile(profile, attrs) do
      record_client_change("oauth_client_profile.update", "client_profile.updated", updated,
        target_type: "oauth_client_profile"
      )

      {:ok, dgettext("user", "Dynamic registration profile updated."), nil}
    else
      nil -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp save_client(_target, _mode, _params), do: {:error, :invalid_mode}

  defp created_client(client, secret) do
    record_client_change("oauth_client.create", "client.created", client)
    {:ok, dgettext("user", "OAuth client created."), secret}
  end

  defp record_client_update(previous, updated) do
    resources = Auth.OAuth.client_resources(updated)

    if resources != Auth.OAuth.client_resources(previous) do
      record_client_change("oauth_client.update_resources", "client.resources_updated", updated,
        metadata: %{"resources" => Enum.map(resources, &to_string/1)}
      )

      dgettext("user", "OAuth client resources updated.")
    else
      record_client_change("oauth_client.update", "client.updated", updated)
      dgettext("user", "OAuth client updated.")
    end
  end

  defp record_client_change(action, event_type, object, opts \\ []) do
    target_type = Keyword.get(opts, :target_type, "oauth_client")
    metadata = Keyword.get(opts, :metadata, %{"client_name" => object.name})
    Backplane.Admin.Audit.record(action, target_type, object.id)

    Auth.Audit.record(event_type, admin_actor(), %{
      target_type: target_type,
      target_id: object.id,
      metadata: metadata
    })
  end

  defp client_form_errors(%Ecto.Changeset{errors: errors}) do
    Enum.map(errors, fn
      {field, error} when field in [:id, :public_identifier] ->
        {:client_id, error}

      {:secret, error} ->
        {:client_secret, error}

      {:authorized_scopes, error} ->
        {:scopes, error}

      {field, _error} = field_error
      when field in [:name, :client_id, :redirect_uris, :client_secret, :scopes, :resources] ->
        field_error

      {_field, error} ->
        {:base, error}
    end)
  end

  defp client_form_errors(:https_required), do: [resources: {https_required_message(), []}]

  defp client_form_errors(:redirect_required),
    do: [redirect_uris: {dgettext("user", "Enter at least one redirect URI."), []}]

  defp client_form_errors(reason), do: [base: {client_error_message(reason), []}]

  defp client_error_message(:not_found), do: dgettext("user", "OAuth client was not found.")

  defp client_error_message(:managed_client),
    do: dgettext("user", "This client is managed by its metadata document.")

  defp client_error_message(:invalid_mode), do: dgettext("user", "Select a registration mode.")

  defp client_error_message(_reason),
    do: dgettext("user", "OAuth client settings could not be saved.")

  defp scopes(action) when action in [:overview, :scopes], do: Auth.OAuth.list_scopes()
  defp scopes(_action), do: []

  defp tokens(action) when action in [:overview, :tokens], do: Auth.Tokens.list_tokens()
  defp tokens(_action), do: []

  defp sessions(:tokens), do: Auth.Accounts.list_sessions()
  defp sessions(_action), do: []

  defp users_by_id(:tokens) do
    Auth.Accounts.list_users()
    |> Map.new(&{&1.id, &1})
  end

  defp users_by_id(_action), do: %{}

  defp overview_stats do
    clients = Auth.OAuth.list_clients()
    tokens = Auth.Tokens.list_tokens()

    [
      %{
        label: dgettext("user", "Clients"),
        value: length(clients),
        note: dgettext("user", "registered OAuth apps")
      },
      %{
        label: dgettext("user", "Scopes"),
        value: length(Auth.OAuth.list_scopes()),
        note: dgettext("user", "grantable permissions")
      },
      %{
        label: dgettext("user", "Tokens"),
        value: Enum.count(tokens, &(token_status(&1) == "Active")),
        note: dgettext("user", "active access grants")
      },
      %{
        label: dgettext("user", "Users"),
        value: length(Auth.Accounts.list_users()),
        note: dgettext("user", "local auth users")
      }
    ]
  end

  defp provider_metadata(issuer) do
    [
      %{
        name: dgettext("user", "Issuer"),
        value: issuer,
        status: dgettext("common", "Active"),
        variant: "success"
      },
      %{
        name: dgettext("user", "Authorization Endpoint"),
        value: "#{issuer}/oauth/authorize",
        status: dgettext("common", "Enabled"),
        variant: "success"
      },
      %{
        name: dgettext("user", "Token Endpoint"),
        value: "#{issuer}/oauth/token",
        status: dgettext("common", "Enabled"),
        variant: "success"
      },
      %{
        name: dgettext("user", "UserInfo Endpoint"),
        value: "#{issuer}/oauth/userinfo",
        status: dgettext("common", "Enabled"),
        variant: "success"
      },
      %{
        name: dgettext("user", "Introspection Endpoint"),
        value: "#{issuer}/oauth/introspect",
        status: dgettext("common", "Enabled"),
        variant: "success"
      },
      %{
        name: dgettext("user", "Revocation Endpoint"),
        value: "#{issuer}/oauth/revoke",
        status: dgettext("common", "Enabled"),
        variant: "success"
      }
    ]
  end

  defp client_policies do
    [
      %{
        name: dgettext("user", "Public clients require PKCE"),
        enforcement: dgettext("user", "Rejected at client registration and token exchange."),
        status: dgettext("user", "Enforced"),
        variant: "success"
      },
      %{
        name: dgettext("user", "Redirect URIs match exactly"),
        enforcement: dgettext("user", "Authorize and token requests must use a registered URI."),
        status: dgettext("user", "Enforced"),
        variant: "success"
      },
      %{
        name: dgettext("user", "Refresh tokens rotate"),
        enforcement: dgettext("user", "Reuse revokes the token family."),
        status: dgettext("user", "Enforced"),
        variant: "success"
      },
      %{
        name: dgettext("user", "Implicit flow disabled"),
        enforcement:
          dgettext("user", "Only authorization code and refresh-token grants are exposed."),
        status: dgettext("user", "Enforced"),
        variant: "success"
      }
    ]
  end

  defp protocol_capabilities do
    [
      %{
        name: dgettext("user", "OIDC discovery"),
        behavior:
          dgettext("user", "/.well-known/openid-configuration advertises issuer metadata."),
        status: dgettext("common", "Enabled"),
        variant: "success"
      },
      %{
        name: dgettext("user", "Authorization code + PKCE"),
        behavior: dgettext("user", "/oauth/authorize issues codes only after local user login."),
        status: dgettext("common", "Enabled"),
        variant: "success"
      },
      %{
        name: dgettext("user", "JWT access tokens"),
        behavior:
          dgettext(
            "user",
            "Access tokens are RS256 signed and backed by server-side revocation state."
          ),
        status: dgettext("common", "Enabled"),
        variant: "success"
      },
      %{
        name: dgettext("user", "UserInfo"),
        behavior:
          dgettext("user", "/oauth/userinfo resolves active bearer tokens to local auth users."),
        status: dgettext("common", "Enabled"),
        variant: "success"
      },
      %{
        name: dgettext("user", "Client credentials grant"),
        behavior: dgettext("user", "Not exposed in the first release."),
        status: dgettext("common", "Disabled"),
        variant: "neutral"
      }
    ]
  end

  defp page(:overview) do
    %{
      title: dgettext("navigation", "Auth Overview"),
      description:
        dgettext("user", "Standalone Backplane OAuth provider inventory and runtime status.")
    }
  end

  defp page(action) when action in @client_pages do
    %{
      title: dgettext("user", "OAuth Clients"),
      description:
        dgettext(
          "user",
          "Applications allowed to request Backplane Auth authorization codes and tokens."
        )
    }
  end

  defp page(:providers) do
    %{
      title: dgettext("user", "OAuth Providers"),
      description:
        dgettext(
          "user",
          "Provider metadata for Backplane's built-in OAuth and OIDC authorization server."
        )
    }
  end

  defp page(:client_policies) do
    %{
      title: dgettext("navigation", "Client Policies"),
      description: dgettext("user", "OAuth client safety rules enforced by Backplane Auth.")
    }
  end

  defp page(:protocol_support) do
    %{
      title: dgettext("navigation", "Protocol Support"),
      description: dgettext("user", "Implemented OAuth and OIDC protocol capabilities.")
    }
  end

  defp page(:tokens) do
    %{
      title: dgettext("user", "OAuth Tokens"),
      description:
        dgettext(
          "user",
          "Issued authorization codes, access tokens, refresh-token families, and revocation state."
        )
    }
  end

  defp page(:scopes) do
    %{
      title: dgettext("user", "OAuth Scopes"),
      description: dgettext("user", "Scope catalog used by OAuth clients and RBAC role grants.")
    }
  end

  defp oauth_issuer do
    :backplane_oauth
    |> Application.get_env(Backplane.Oauth, [])
    |> Keyword.get(:issuer, "")
    |> String.trim_trailing("/")
  end

  defp scope_names(scopes) when is_list(scopes) do
    scopes
    |> Enum.map(& &1.name)
    |> Enum.sort()
  end

  defp scope_names(_scopes), do: []

  defp client_attrs(params, mode) do
    permissions = %{
      scopes: split_values(Map.get(params, "scopes")),
      resources: selected_resources(Map.get(params, "resources"))
    }

    if mode == "dcr" do
      permissions
    else
      Map.merge(permissions, %{
        name: Map.get(params, "name"),
        redirect_uris: split_values(Map.get(params, "redirect_uris")),
        client_secret: if(mode == "secret", do: Map.get(params, "client_secret"))
      })
    end
  end

  defp client_form_values(params) do
    values =
      params
      |> Map.take(~w(name client_id redirect_uris scopes))
      |> Map.filter(fn {_key, value} -> is_binary(value) end)

    values =
      if Map.has_key?(params, "enabled"),
        do: Map.put(values, "enabled", truthy?(params["enabled"])),
        else: values

    case Map.fetch(params, "resources") do
      {:ok, resources} ->
        Map.put(
          values,
          "resources",
          Map.new(selected_resources(resources), &{to_string(&1), true})
        )

      :error ->
        values
    end
  end

  defp selected_resources(resources) when is_map(resources) do
    Auth.Resources.keys()
    |> Enum.filter(fn resource ->
      truthy?(Map.get(resources, Atom.to_string(resource)))
    end)
  end

  defp selected_resources(_resources), do: []

  defp blank_value?(nil), do: true
  defp blank_value?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank_value?(_value), do: false

  defp scope_attrs(params) do
    %{
      name: Map.get(params, "name"),
      label: Map.get(params, "label"),
      public: truthy?(Map.get(params, "public"))
    }
  end

  defp split_values(value) when is_binary(value) do
    value
    |> String.split([",", "\n", "\r", "\t", " "], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp split_values(_value), do: []

  defp truthy?(value) when value in [true, "true", "on", "1"], do: true
  defp truthy?(_value), do: false

  defp resource_label(:mcp), do: "MCP"
  defp resource_label(:v1), do: "LLM API"
  defp resource_label(:skill_protocol), do: "Skill Protocol"

  defp resource_form_label(:mcp), do: dgettext("admin", "MCP (/mcp)")
  defp resource_form_label(:v1), do: dgettext("admin", "LLM API (/v1)")

  defp resource_form_label(:skill_protocol),
    do: dgettext("admin", "Skill Protocol (/skill-protocol/v1)")

  defp resource_variant(:mcp), do: "info"
  defp resource_variant(:v1), do: "secondary"
  defp resource_variant(:skill_protocol), do: "neutral"

  defp client_name(%{client: %{name: name}}) when is_binary(name) and name != "", do: name
  defp client_name(%{client_id: client_id}) when is_binary(client_id), do: client_id
  defp client_name(_token), do: dgettext("user", "Unknown client")

  defp subject_label(%{sub: sub}, users_by_id) when is_binary(sub) do
    case Map.get(users_by_id, sub) do
      %{email: email} when is_binary(email) -> email
      _user -> sub
    end
  end

  defp subject_label(_token, _users_by_id), do: dgettext("user", "Unknown subject")

  defp token_status(%{revoked_at: %DateTime{}}), do: "Revoked"

  defp token_status(%{expires_at: expires_at}) when is_integer(expires_at) do
    if expires_at > System.system_time(:second), do: "Active", else: "Expired"
  end

  defp token_status(_token), do: "Unknown"

  defp session_status(%{revoked_at: %DateTime{}}), do: "Revoked"

  defp session_status(%{expires_at: %DateTime{} = expires_at}) do
    if DateTime.compare(expires_at, DateTime.utc_now()) == :gt, do: "Active", else: "Expired"
  end

  defp session_status(_session), do: "Unknown"

  defp status_label("Active"), do: dgettext("common", "Active")
  defp status_label("Revoked"), do: dgettext("user", "Revoked")
  defp status_label("Expired"), do: dgettext("user", "Expired")
  defp status_label(_status), do: dgettext("common", "Unknown")

  defp token_status_variant(token) do
    case token_status(token) do
      "Active" -> "success"
      "Revoked" -> "error"
      "Expired" -> "warning"
      _status -> "neutral"
    end
  end

  defp session_status_variant(session) do
    case session_status(session) do
      "Active" -> "success"
      "Revoked" -> "error"
      "Expired" -> "warning"
      _status -> "neutral"
    end
  end

  defp format_unix(expires_at) when is_integer(expires_at) do
    expires_at
    |> DateTime.from_unix!()
    |> format_datetime()
  end

  defp format_unix(_expires_at), do: dgettext("common", "Unknown")

  defp format_datetime(%DateTime{} = datetime),
    do: Calendar.strftime(datetime, "%Y-%m-%d %H:%M:%S UTC")
end
