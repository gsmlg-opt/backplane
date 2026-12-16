defmodule Backplane.Admin.AuthSettingsLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Auth
  alias Backplane.Repo
  alias Backplane.Oauth.Ecto.ClientStore
  alias Backplane.Oauth.Ecto.Clients, as: BorutaClients

  @https_required_message "OAuth protected resources require an HTTPS API origin."

  test "renders Auth as a top-level section with OAuth, RBAC, and Audit groups", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/auth/overview")

    assert html =~ ~s(href="/auth/overview")
    assert html =~ ">Auth<"
    assert html =~ "Overview"
    assert html =~ "OAuth"
    assert html =~ "Providers"
    assert html =~ "Clients"
    assert html =~ "Client Policies"
    assert html =~ "Tokens"
    assert html =~ "Scopes"
    assert html =~ "Protocol Support"
    assert html =~ "RBAC"
    assert html =~ "Users"
    assert html =~ "Roles"
    assert html =~ "Assignments"
    assert html =~ "Audit"

    refute html =~ "OAuth 2.0"
    refute html =~ "OAuth 2.1"
  end

  test "OAuth menu routes render management surfaces", %{conn: conn} do
    for {path, heading} <- [
          {"/auth/overview", "Auth Overview"},
          {"/auth/oauth/providers", "OAuth Providers"},
          {"/auth/oauth/clients", "OAuth Clients"},
          {"/auth/oauth/client-policies", "Client Policies"},
          {"/auth/oauth/tokens", "OAuth Tokens"},
          {"/auth/oauth/scopes", "OAuth Scopes"},
          {"/auth/oauth/protocol-support", "Protocol Support"}
        ] do
      {:ok, _view, html} = live(conn, path)
      assert html =~ heading
    end
  end

  test "RBAC menu routes render management surfaces", %{conn: conn} do
    for {path, heading} <- [
          {"/auth/rbac/users", "RBAC Users"},
          {"/auth/rbac/roles", "RBAC Roles"},
          {"/auth/rbac/assignments", "Role Assignments"}
        ] do
      {:ok, _view, html} = live(conn, path)
      assert html =~ heading
    end
  end

  test "Auth audit route renders audit surface", %{conn: conn} do
    {:ok, _event} =
      Auth.Audit.record("client.disabled", %{actor_type: "auth_admin", actor_id: "admin-1"}, %{
        target_type: "oauth_client",
        target_id: "client-1",
        severity: "warning",
        metadata: %{"client_name" => "GSMLG App Backend", "client_secret" => "hidden"}
      })

    {:ok, _view, html} = live(conn, "/auth/audit")

    assert html =~ "Auth Audit"
    assert html =~ "client.disabled"
    assert html =~ "warning"
    assert html =~ "oauth_client"
    assert html =~ "GSMLG App Backend"
    refute html =~ "client_secret"
    refute html =~ "Persistent Auth audit storage is not implemented yet"
  end

  test "Auth audit route filters events by severity and event type", %{conn: conn} do
    {:ok, _info_event} =
      Auth.Audit.record("login.success", %{actor_type: "auth_admin", actor_id: "admin-1"}, %{
        target_type: "auth_user",
        target_id: "user-1",
        severity: "info"
      })

    {:ok, error_event} =
      Auth.Audit.record(
        "token.refresh_reuse_detected",
        %{actor_type: "oauth_client", actor_id: "client-1"},
        %{
          target_type: "oauth_token",
          target_id: "token-1",
          severity: "error"
        }
      )

    {:ok, view, html} =
      live(conn, "/auth/audit?event_type=token.refresh_reuse_detected&severity=error")

    assert html =~ ~s(id="auth-audit-table-grid")
    assert html =~ "token.refresh_reuse_detected"
    assert html =~ "error"
    refute html =~ "login.success"
    assert has_element?(view, "#auth-audit-table td[data-label='Event ID']", error_event.id)
    assert has_element?(view, "#auth-audit-table td[data-label='Actor type']", "oauth_client")
    assert has_element?(view, "#auth-audit-table td[data-label='Actor ID']", "client-1")
    assert has_element?(view, "#auth-audit-table td[data-label='Target type']", "oauth_token")
    assert has_element?(view, "#auth-audit-table td[data-label='Target ID']", "token-1")
    refute has_element?(view, "#auth-audit-table td[data-label=Event]", error_event.id)

    render_hook(view, "filter", %{"severity" => ["info", "error"]})

    assert Plug.Conn.Query.decode(URI.parse(assert_patch(view)).query) == %{
             "severity" => ["info", "error"]
           }

    assert has_element?(view, "#auth-audit-table tbody", "login.success")
    assert has_element?(view, "#auth-audit-table tbody", "token.refresh_reuse_detected")
  end

  test "OAuth clients page lists real clients and disables them", %{conn: conn} do
    client =
      oauth_client!(
        name: "GSMLG App Backend",
        redirect_uris: ["https://backend.gsmlg.test/auth/callback"],
        scopes: ["openid", "profile", "app:read"],
        resources: [:mcp, :v1],
        confidential: true,
        pkce: true
      )

    identity_client = oauth_client!(name: "Identity Only Client", resources: [])

    {:ok, view, html} = live(conn, "/auth/oauth/clients")

    assert html =~ "OAuth Clients"
    assert html =~ "GSMLG App Backend"
    assert html =~ client.id
    assert html =~ "Client ID + Secret"
    assert has_element?(view, "#oauth-client-table td[data-label='Client ID']", client.id)

    assert has_element?(
             view,
             "#oauth-client-table td[data-label=PKCE] [data-grid-value=true]",
             "Enabled"
           )

    refute has_element?(view, "#oauth-client-table td[data-label=Client]", client.id)
    refute has_element?(view, "#oauth-client-table td[data-label=Type]", "Enabled")
    assert html =~ "app:read"
    assert html =~ "https://backend.gsmlg.test/auth/callback"
    assert has_element?(view, "#oauth-client-table", "MCP")
    assert has_element?(view, "#oauth-client-table", "LLM API")
    assert has_element?(view, "#oauth-client-table", "Identity only")

    assert has_element?(
             view,
             ~s(#oauth-client-table a[href="/auth/oauth/clients/#{client.id}/edit"]),
             "Edit"
           )

    assert has_element?(
             view,
             ~s(#oauth-client-table a[href="/auth/oauth/clients/#{identity_client.id}/edit"]),
             "Edit"
           )

    refute html =~ "List DCR-created clients"

    html =
      view
      |> element(~s(button[phx-click="disable-client"][phx-value-id="#{client.id}"]))
      |> render_click()

    assert html =~ "Disabled"
    assert %{"disabled" => true} = Auth.OAuth.get_client(client.id).metadata

    assert has_element?(
             view,
             ~s(#oauth-client-table a[href="/auth/oauth/clients/#{client.id}/edit"]),
             "Edit"
           )
  end

  test "OAuth clients page creates clients and rotates confidential secrets", %{conn: conn} do
    scope!("openid")
    scope!("app:read")

    {:ok, view, _html} = live(conn, "/auth/oauth/clients")
    refute has_element?(view, "#oauth-client-form")
    view |> element("#add-oauth-client", "Add") |> render_click()
    assert_patch(view, "/auth/oauth/clients/new")

    assert has_element?(
             view,
             "#oauth-client-mode option[value='pkce'][selected]",
             "Client ID + PKCE"
           )

    assert has_element?(view, "#oauth-client-mode option[value='secret']", "Client ID + Secret")

    assert has_element?(
             view,
             "#oauth-client-mode option[value='dynamic']",
             "Dynamic registration"
           )

    render_change(view, "validate-client", %{"client" => %{"mode" => "secret"}})

    html =
      view
      |> form("#oauth-client-form", %{
        "client" => %{
          "name" => "Created Backend",
          "redirect_uris" => "https://created.example.test/auth/callback",
          "scopes" => "openid app:read",
          "mode" => "secret"
        }
      })
      |> render_submit()

    assert html =~ "Created Backend"
    assert html =~ "Client secret"
    assert html =~ "app:read"
    assert_patch(view, "/auth/oauth/clients")
    refute has_element?(view, "#oauth-client-modal")

    created = Enum.find(Auth.OAuth.list_clients(), &(&1.name == "Created Backend"))
    assert created.confidential
    assert Auth.OAuth.client_resources(created) == []
    assert html =~ created.secret

    old_secret = created.secret

    html =
      view
      |> element(~s(button[phx-click="rotate-client-secret"][phx-value-id="#{created.id}"]))
      |> render_click()

    assert html =~ "Client secret"
    rotated = Auth.OAuth.get_client(created.id)
    assert rotated.secret != old_secret
    assert html =~ rotated.secret
    render_click(view, "dismiss-client-secret")
    refute has_element?(view, "#oauth-client-secret")

    assert [
             %{action: "oauth_client.rotate_secret", target_id: target_id},
             %{action: "oauth_client.create", target_id: target_id}
           ] = Backplane.Admin.Audit.list()

    assert target_id == created.id
    refute inspect(Backplane.Admin.Audit.list()) =~ old_secret
    refute inspect(Backplane.Admin.Audit.list()) =~ rotated.secret
  end

  test "OAuth clients page creates a public PKCE client with the selected resources", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/auth/oauth/clients/new")

    assert has_element?(
             view,
             ~s(#oauth-client-resource-mcp[name="client[resources][mcp]"])
           )

    assert has_element?(
             view,
             ~s(#oauth-client-resource-v1[name="client[resources][v1]"])
           )

    refute has_element?(view, "#oauth-client-resource-mcp[checked]")
    refute has_element?(view, "#oauth-client-resource-v1[checked]")
    refute has_element?(view, ~s(#oauth-client-form input[name="client[client_secret]"]))

    html =
      view
      |> form("#oauth-client-form", %{
        "client" => %{
          "name" => "Resource Client",
          "client_id" => "public-resource-client",
          "redirect_uris" => "https://resource-client.example.test/auth/callback",
          "scopes" => "",
          "mode" => "pkce",
          "resources" => %{"mcp" => "true", "v1" => "true"}
        }
      })
      |> render_submit()

    assert html =~ "Resource Client"

    client = Enum.find(Auth.OAuth.list_clients(), &(&1.name == "Resource Client"))
    assert Auth.OAuth.client_resources(client) == [:mcp, :v1]
    assert client.pkce
    refute client.confidential
    assert Backplane.Oauth.Client.protocol_id(client) == "public-resource-client"
    refute has_element?(view, "#oauth-client-secret")
  end

  test "OAuth client edit route preselects assigned resources", %{conn: conn} do
    client =
      oauth_client!(
        name: "Editable Resource Client",
        resources: [:mcp],
        metadata: %{"tenant" => "alpha"}
      )

    {:ok, view, html} = live(conn, "/auth/oauth/clients/#{client.id}/edit")

    assert html =~ "Editable Resource Client"
    assert has_element?(view, "dialog#oauth-client-modal")
    assert has_element?(view, "#oauth-client-form")
    assert has_element?(view, ~s(#oauth-client-form input[name="client[client_id]"][readonly]))
    assert has_element?(view, "#oauth-client-resource-mcp[checked]")
    refute has_element?(view, "#oauth-client-resource-v1[checked]")
  end

  test "OAuth client modal requires a redirect before creating a static client", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/auth/oauth/clients/new")

    html =
      view
      |> form("#oauth-client-form", client: %{name: "No Redirect Client", redirect_uris: ""})
      |> render_submit()

    assert html =~ "Enter at least one redirect URI."
    assert has_element?(view, "#oauth-client-modal")
    refute Enum.any?(Auth.OAuth.list_clients(), &(&1.name == "No Redirect Client"))
  end

  test "OAuth client modal creates and manages a name-only dynamic profile", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/auth/oauth/clients/new")
    render_change(view, "validate-client", %{"client" => %{"mode" => "dynamic"}})

    refute has_element?(view, ~s(#oauth-client-form [name="client[redirect_uris]"]))
    refute has_element?(view, ~s(#oauth-client-form [name="client[client_id]"]))
    refute has_element?(view, "#oauth-client-resource-mcp")
    refute has_element?(view, "#oauth-client-profile-enabled")

    view
    |> form("#oauth-client-form", client: %{name: "Desktop App", mode: "dynamic"})
    |> render_submit()

    assert_patch(view, "/auth/oauth/clients")
    assert has_element?(view, "#oauth-client-table", "Desktop App")
    assert has_element?(view, "#oauth-client-table", "Dynamic registration")
    assert Auth.OAuth.list_clients() == []
    [profile] = Auth.DynamicRegistration.list_profiles()
    assert profile.name == "Desktop App"
    assert profile.enabled
    refute has_element?(view, "#oauth-client-table td[data-label='Client'] code", profile.id)
    refute has_element?(view, "#oauth-client-table td[data-label='Client ID']", profile.id)
    assert has_element?(view, "#oauth-client-table td[data-label='PKCE']", "—")

    view |> element("#edit-oauth-client-profile-#{profile.id}") |> render_click()
    assert_patch(view, "/auth/oauth/clients/profiles/#{profile.id}/edit")
    render_hook(view, "cancel", %{})
    assert_patch(view, "/auth/oauth/clients")
    refute has_element?(view, "#oauth-client-modal")

    view |> element("#edit-oauth-client-profile-#{profile.id}") |> render_click()
    view |> form("#oauth-client-form", client: %{name: "Desktop App Updated"}) |> render_submit()
    assert_patch(view, "/auth/oauth/clients")
    assert Auth.DynamicRegistration.get_profile(profile.id).name == "Desktop App Updated"

    view
    |> element(~s(button[phx-click="disable-client-profile"][phx-value-id="#{profile.id}"]))
    |> render_click()

    refute Auth.DynamicRegistration.get_profile(profile.id).enabled
    assert has_element?(view, "#oauth-client-table", "Disabled")

    view |> element("#edit-oauth-client-profile-#{profile.id}") |> render_click()
    assert has_element?(view, "#oauth-client-profile-enabled")
    refute has_element?(view, "#oauth-client-profile-enabled[checked]")

    view |> form("#oauth-client-form", client: %{enabled: "true"}) |> render_submit()
    assert_patch(view, "/auth/oauth/clients")
    assert Auth.DynamicRegistration.get_profile(profile.id).enabled
  end

  test "issued dynamic client keeps its name and redirects while an operator grants access", %{
    conn: conn
  } do
    {:ok, profile} = Auth.DynamicRegistration.create_profile(%{name: "Registered App"})

    client =
      oauth_client!(
        name: profile.name,
        redirect_uris: ["https://app.example.test/client/callback"],
        resources: [],
        metadata: %{"dcr_profile_id" => profile.id},
        confidential: false
      )

    {:ok, view, _html} = live(conn, "/auth/oauth/clients/#{client.id}/edit")

    assert has_element?(view, "#oauth-client-table", "Dynamically registered")
    assert has_element?(view, ~s(#oauth-client-form input[name="client[name]"][readonly]))

    assert has_element?(
             view,
             ~s(#oauth-client-form textarea[name="client[redirect_uris]"][readonly])
           )

    refute has_element?(view, ~s(#oauth-client-form [name="client[client_secret]"]))

    view
    |> form("#oauth-client-form",
      client: %{scopes: "openid memory::get", resources: %{mcp: "true"}}
    )
    |> render_submit()

    assert_patch(view, "/auth/oauth/clients")
    updated = Auth.OAuth.get_client(client.id)
    assert updated.name == client.name
    assert updated.redirect_uris == client.redirect_uris
    refute updated.confidential
    assert updated.metadata["dcr_profile_id"] == profile.id
    assert Auth.OAuth.client_resources(updated) == [:mcp]
    assert scope_names(updated.authorized_scopes) == ["memory::get", "openid"]
  end

  test "OAuth client modal accepts an explicit confidential secret without displaying it", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/auth/oauth/clients/new")
    render_change(view, "validate-client", %{"client" => %{"mode" => "secret"}})
    initial_secret = "fixture-client-secret-initial-1234567890"
    replacement_secret = "fixture-client-secret-replaced-1234567890"

    html =
      view
      |> form("#oauth-client-form",
        client: %{
          mode: "secret",
          name: "Explicit Secret Client",
          client_secret: initial_secret,
          redirect_uris: "https://app.example.test/callback"
        }
      )
      |> render_submit()

    refute html =~ initial_secret
    refute has_element?(view, "#oauth-client-secret")
    created = Enum.find(Auth.OAuth.list_clients(), &(&1.name == "Explicit Secret Client"))
    assert created.secret == initial_secret
    assert created.pkce

    view |> element("#edit-oauth-client-#{created.id}") |> render_click()

    html =
      view
      |> form("#oauth-client-form", client: %{client_secret: replacement_secret})
      |> render_submit()

    refute html =~ replacement_secret
    assert Auth.OAuth.get_client(created.id).secret == replacement_secret
    refute has_element?(view, "#oauth-client-secret")
  end

  test "OAuth client resource updates preserve client state and record an audit event", %{
    conn: conn
  } do
    scope!("openid")
    scope!("app:read")

    client =
      oauth_client!(
        name: "Preserved Resource Client",
        scopes: ["openid", "app:read"],
        resources: [:mcp, :v1],
        metadata: %{"tenant" => "alpha"},
        confidential: true
      )

    original_secret = client.secret
    {:ok, disabled} = Auth.OAuth.disable_client(client)

    {:ok, view, _html} = live(conn, "/auth/oauth/clients/#{disabled.id}/edit")

    html =
      view
      |> form("#oauth-client-form", %{
        "client" => %{"resources" => %{"mcp" => "false", "v1" => "true"}}
      })
      |> render_submit()

    assert html =~ "OAuth client resources updated."
    assert_patch(view, "/auth/oauth/clients")

    updated = Auth.OAuth.get_client(client.id)
    assert Auth.OAuth.client_resources(updated) == [:v1]
    assert updated.metadata["tenant"] == "alpha"
    assert Auth.OAuth.client_disabled?(updated)
    assert scope_names(updated.authorized_scopes) == ["app:read", "openid"]
    assert updated.secret == original_secret

    assert [event] = Auth.Audit.list_events(event_type: "client.resources_updated")
    assert event.target_type == "oauth_client"
    assert event.target_id == client.id

    assert event.metadata == %{"resources" => ["v1"]}
  end

  test "OAuth client resource updates refresh the Boruta client cache immediately", %{conn: conn} do
    client = oauth_client!(name: "Cached Resource Client", resources: [])

    cached_before = prime_client_cache(client.id)
    assert (cached_before.metadata || %{})["backplane_resources"] == []

    {:ok, view, _html} = live(conn, "/auth/oauth/clients/#{client.id}/edit")

    view
    |> form("#oauth-client-form", %{
      "client" => %{"resources" => %{"mcp" => "true", "v1" => "false"}}
    })
    |> render_submit()

    cached_after = BorutaClients.get_client(client.id)
    assert cached_after.metadata["backplane_resources"] == ["mcp"]
  end

  test "OAuth client edit redirects missing and malformed client IDs with an error", %{conn: conn} do
    for id <- [Ecto.UUID.generate(), "not-a-uuid"] do
      assert {:error,
              {:live_redirect,
               %{to: "/auth/oauth/clients", flash: %{"error" => "OAuth client was not found."}}}} =
               live(conn, "/auth/oauth/clients/#{id}/edit")
    end
  end

  test "OAuth client resource updates show a generic error when the client disappears", %{
    conn: conn
  } do
    client = oauth_client!(name: "Deleted Resource Client", resources: [:mcp])
    {:ok, view, _html} = live(conn, "/auth/oauth/clients/#{client.id}/edit")
    Repo.delete!(client)

    html =
      view
      |> form("#oauth-client-form", %{
        "client" => %{"resources" => %{"mcp" => "false", "v1" => "true"}}
      })
      |> render_submit()

    assert html =~ "OAuth client was not found."
    assert has_element?(view, "dialog#oauth-client-modal")
    assert Auth.Audit.list_events(event_type: "client.resources_updated") == []
  end

  test "OAuth resource create and edit HTTPS errors are visible and atomic", %{conn: conn} do
    scope!("openid")
    scope!("app:read")

    client =
      oauth_client!(
        name: "HTTPS Existing Client",
        scopes: ["openid", "app:read"],
        resources: [:mcp],
        metadata: %{"tenant" => "alpha"},
        confidential: true
      )

    persisted_before = Auth.OAuth.get_client(client.id)
    cached_before = prime_client_cache(client.id)
    require_https_resource_origins()

    {:ok, create_view, _html} = live(conn, "/auth/oauth/clients/new")

    create_html =
      create_view
      |> form("#oauth-client-form", %{
        "client" => %{
          "name" => "Rejected HTTP Client",
          "redirect_uris" => "https://rejected.example.test/auth/callback",
          "scopes" => "https:atomic",
          "mode" => "pkce",
          "resources" => %{"mcp" => "true", "v1" => "false"}
        }
      })
      |> render_submit()

    assert create_html =~ @https_required_message
    refute Enum.any?(Auth.OAuth.list_clients(), &(&1.name == "Rejected HTTP Client"))
    refute Auth.OAuth.get_scope("https:atomic")

    {:ok, edit_view, _html} = live(conn, "/auth/oauth/clients/#{client.id}/edit")

    edit_html =
      edit_view
      |> form("#oauth-client-form", %{
        "client" => %{"resources" => %{"mcp" => "false", "v1" => "true"}}
      })
      |> render_submit()

    assert edit_html =~ @https_required_message

    persisted_after = Auth.OAuth.get_client(client.id)
    assert persisted_after.metadata == persisted_before.metadata
    assert scope_names(persisted_after.authorized_scopes) == ["app:read", "openid"]
    assert persisted_after.secret == persisted_before.secret
    assert BorutaClients.get_client(client.id) == cached_before
  end

  test "OAuth client list and edit pages never render stored secrets", %{conn: conn} do
    client =
      oauth_client!(
        name: "Secret Safe Client",
        resources: [:mcp],
        confidential: true
      )

    stored_secret = client.secret

    {:ok, _list_view, list_html} = live(conn, "/auth/oauth/clients")
    refute list_html =~ stored_secret
    refute list_html =~ "Client secret"

    {:ok, edit_view, edit_html} = live(conn, "/auth/oauth/clients/#{client.id}/edit")
    refute edit_html =~ stored_secret

    assert has_element?(
             edit_view,
             ~s(#oauth-client-form input[name="client[client_secret]"][type="password"])
           )
  end

  test "OAuth scopes page lists the real scope catalog", %{conn: conn} do
    scope!("gsmlg:read", label: "Read GSMLG data")

    {:ok, _view, html} = live(conn, "/auth/oauth/scopes")

    assert html =~ "OAuth Scopes"
    assert html =~ "gsmlg:read"
    assert html =~ "Read GSMLG data"
    assert html =~ "Public"
    refute html =~ "Scopes map OAuth grants"
  end

  test "OAuth scopes page creates scopes", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/auth/oauth/scopes")

    html =
      view
      |> form("#oauth-scope-form", %{
        "scope" => %{"name" => "reports:read", "label" => "Read reports", "public" => "true"}
      })
      |> render_submit()

    assert html =~ "reports:read"
    assert html =~ "Read reports"

    assert %Backplane.Oauth.Ecto.Scope{name: "reports:read"} =
             Auth.OAuth.get_scope("reports:read")
  end

  test "OAuth tokens page lists issued tokens and revokes access", %{conn: conn} do
    user = auth_user!(email: "token-user@example.com", name: "Token User")

    client =
      oauth_client!(
        name: "GSMLG Umbrella",
        scopes: ["openid", "profile", "app:read"],
        confidential: false,
        pkce: true
      )

    token = Backplane.Auth.Fixtures.access_token_fixture!(user, client, ["openid", "app:read"])
    access_token = token.value

    {:ok, view, html} = live(conn, "/auth/oauth/tokens")

    assert html =~ "OAuth Tokens"
    assert has_element?(view, "#oauth-token-table td[data-label='Token ID']", token.id)
    assert has_element?(view, "#oauth-token-table td[data-label='Type']", "access_token")
    assert html =~ "GSMLG Umbrella"
    assert html =~ "token-user@example.com"
    assert html =~ "openid app:read"
    assert html =~ "Active"
    refute html =~ access_token
    refute html =~ "Token revocation belongs here"

    html =
      view
      |> element(~s(button[phx-click="revoke-token"][phx-value-id="#{token.id}"]))
      |> render_click()

    assert html =~ "Revoked"
    assert {:error, :invalid_token} = Auth.Tokens.verify_access_token(access_token)
  end

  test "OAuth tokens page lists and revokes browser sessions", %{conn: conn} do
    user = auth_user!(email: "session-user@example.com", name: "Session User")
    {:ok, %{session: session}} = Auth.Accounts.create_session(user)

    {:ok, view, html} = live(conn, "/auth/oauth/tokens")

    assert html =~ "Browser Sessions"
    assert has_element?(view, "#auth-session-table td[data-label='Session ID']", session.id)
    assert has_element?(view, "#auth-session-table td[data-label='User']", "Session User")
    assert has_element?(view, "#auth-session-table td[data-label='Email']", user.email)
    refute has_element?(view, "#auth-session-table td[data-label='User']", user.email)
    assert html =~ "Active"

    html =
      view
      |> element(~s(button[phx-click="revoke-session"][phx-value-id="#{session.id}"]))
      |> render_click()

    assert html =~ "Revoked"
    assert {:error, :not_found} = Auth.Accounts.get_session_by_token("invalid-token")
    assert Enum.find(Auth.Accounts.list_sessions(), &(&1.id == session.id)).revoked_at
  end

  test "RBAC users page lists local auth users and disables them", %{conn: conn} do
    user = auth_user!(email: "admin@example.com", name: "Admin Example")

    {:ok, view, html} = live(conn, "/auth/rbac/users")

    assert html =~ "RBAC Users"
    assert html =~ "Admin Example"
    assert html =~ "admin@example.com"
    assert html =~ "Active"
    refute html =~ "Bootstrap Admin"

    html =
      view
      |> element(~s(button[phx-click="disable-user"][phx-value-id="#{user.id}"]))
      |> render_click()

    assert html =~ "Inactive"
    refute Auth.Accounts.get_user(user.id).active
  end

  test "RBAC users table shows only confirmed TOTP enrollments as enabled", %{conn: conn} do
    enrolled = auth_user!([])
    pending = auth_user!([])
    unenrolled = auth_user!([])

    {:ok, %{session: enrolled_session}} = Auth.Accounts.create_session(enrolled)
    {:ok, %{session: pending_session}} = Auth.Accounts.create_session(pending)
    {:ok, secret} = Auth.MFA.enroll(enrolled, enrolled_session)
    {:ok, pending_secret} = Auth.MFA.enroll(pending, pending_session)

    step = div(System.system_time(:second), 30)
    code = Auth.MFA.totp(Base.decode32!(secret, padding: false), step)
    {:ok, recovery_codes} = Auth.MFA.confirm(enrolled, enrolled_session, code)

    {:ok, view, html} = live(conn, "/auth/rbac/users")

    assert has_element?(view, "#auth-user-table thead th", "2FA (TOTP)")
    assert has_element?(view, "#auth-user-totp-#{enrolled.id}", "Enabled")
    assert has_element?(view, "#auth-user-totp-#{pending.id}", "Not enabled")
    assert has_element?(view, "#auth-user-totp-#{unenrolled.id}", "Not enabled")
    refute Enum.any?([secret, pending_secret | recovery_codes], &String.contains?(html, &1))
  end

  test "empty RBAC user list shows table headers and opens Add", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/auth/rbac/users")

    assert has_element?(view, "table#auth-user-table thead th", "Status")
    assert has_element?(view, "table#auth-user-table thead th", "Actions")
    assert has_element?(view, "table#auth-user-table caption", "No local Auth users.")
    refute has_element?(view, "#auth-user-form")

    view |> element("#add-auth-user", "Add") |> render_click()

    assert has_element?(view, "dialog#auth-user-modal")
    assert has_element?(view, "#auth-user-form label", "Email")
    assert has_element?(view, "#auth-user-form label", "Username")
    assert has_element?(view, "#auth-user-form label", "Password")
    assert has_element?(view, "#auth-user-form input[type='email'][required]")
    assert has_element?(view, "#auth-user-form input[name='user[name]'][required]")
    assert has_element?(view, "#auth-user-form input[type='password'][minlength='8'][required]")
    assert has_element?(view, "#auth-user-form button[type='submit']", "Save")
    assert has_element?(view, "#cancel-auth-user", "Cancel")

    render_hook(view, "cancel", %{})

    refute has_element?(view, "#auth-user-form")
    assert has_element?(view, "#auth-user-table caption", "No local Auth users.")
    assert Auth.Accounts.list_users() == []
  end

  test "RBAC users page creates an active password user from the modal", %{conn: conn} do
    {:ok, role} = Auth.RBAC.create_role(%{name: "report-viewer", label: "Report Viewer"})
    {:ok, view, _html} = live(conn, "/auth/rbac/users")
    password = "12345678"

    view |> element("#add-auth-user") |> render_click()

    assert has_element?(
             view,
             ~s(#auth-user-form input[name="user[role_ids][]"][value="#{role.id}"])
           )

    html =
      view
      |> form("#auth-user-form", %{
        "user" => %{
          "email" => "created-user@example.com",
          "name" => "Created User",
          "password" => password,
          "role_ids" => [role.id]
        }
      })
      |> render_submit()

    refute has_element?(view, "#auth-user-form")
    refute has_element?(view, "#auth-user-table caption", "No local Auth users.")
    assert has_element?(view, "#auth-user-table tbody tr", "Created User")
    assert has_element?(view, "#auth-user-table tbody tr", "created-user@example.com")
    assert has_element?(view, "#auth-user-table tbody td[data-label='Roles']", "Report Viewer")
    refute html =~ password

    assert {:ok, user} =
             Auth.Accounts.authenticate(
               "created-user@example.com",
               password
             )

    assert user.name == "Created User"
    assert user.active
    assert role_ids(user) == [role.id]

    assert [%{action: "auth_user.create", target_id: target_id} = event] =
             Backplane.Admin.Audit.list()

    assert target_id == user.id
    refute inspect(event) =~ password
    refute inspect(event) =~ "created-user@example.com"
  end

  test "invalid password keeps Add open without creating a partial account", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/auth/rbac/users")
    view |> element("#add-auth-user") |> render_click()

    html =
      view
      |> form("#auth-user-form",
        user: %{
          email: "failed-create@example.com",
          name: "Unsaved User",
          password: "abc1234"
        }
      )
      |> render_submit()

    assert has_element?(view, "#auth-user-form input[type='password'][aria-invalid='true']")
    assert has_element?(view, "#auth-user-form input[value='failed-create@example.com']")
    assert has_element?(view, "#auth-user-form input[value='Unsaved User']")
    refute html =~ "abc1234"
    assert Auth.Accounts.list_users() == []
    assert Backplane.Admin.Audit.list() == []

    render_hook(view, "cancel", %{})
    view |> element("#add-auth-user") |> render_click()

    refute has_element?(view, "#auth-user-form input[value='failed-create@example.com']")
    refute has_element?(view, "#auth-user-form input[value='Unsaved User']")
    refute has_element?(view, "#auth-user-form input[aria-invalid='true']")
  end

  test "duplicate email stays in the Add modal with an email error", %{conn: conn} do
    user = auth_user!(email: "existing@example.com", name: "Existing User")
    {:ok, view, _html} = live(conn, "/auth/rbac/users")
    view |> element("#add-auth-user") |> render_click()

    view
    |> form("#auth-user-form",
      user: %{email: user.email, name: "Duplicate User", password: "a valid duplicate password"}
    )
    |> render_submit()

    assert has_element?(view, "#auth-user-form input[type='email'][aria-invalid='true']")
    assert Auth.Accounts.list_users() == [user]
    assert Backplane.Admin.Audit.list() == []
  end

  test "editing a user replaces the selected roles and preserves the password", %{conn: conn} do
    user = auth_user!(name: "Old Username")
    password = "the current password"
    {:ok, _} = Auth.Accounts.set_password(user, password)
    {:ok, %{token: token}} = Auth.Accounts.create_session(user)
    {:ok, kept} = Auth.RBAC.create_role(%{name: "editor", label: "Editor"})
    {:ok, removed} = Auth.RBAC.create_role(%{name: "auditor", label: "Auditor"})
    {:ok, added} = Auth.RBAC.create_role(%{name: "reviewer", label: "Reviewer"})
    {:ok, _} = Auth.RBAC.assign_user_role(user, kept)
    {:ok, _} = Auth.RBAC.assign_user_role(user, removed)

    {:ok, view, _html} = live(conn, "/auth/rbac/users")
    assert has_element?(view, "#auth-user-table tbody td[data-label='Roles']", "Auditor")
    view |> element("#edit-auth-user-#{user.id}") |> render_click()

    assert has_element?(view, ~s(#auth-user-form input[value="#{kept.id}"][checked]))
    assert has_element?(view, ~s(#auth-user-form input[value="#{removed.id}"][checked]))
    refute has_element?(view, ~s(#auth-user-form input[value="#{added.id}"][checked]))
    refute has_element?(view, "#auth-user-form input[type='password']")
    refute has_element?(view, "#auth-user-password-form")

    view
    |> form("#auth-user-form", user: %{name: "New Username", role_ids: [kept.id, added.id]})
    |> render_submit()

    refute has_element?(view, "#auth-user-modal")
    assert has_element?(view, "#auth-user-table tbody tr", "New Username")
    assert has_element?(view, "#auth-user-table tbody td[data-label='Roles']", "Editor")
    assert has_element?(view, "#auth-user-table tbody td[data-label='Roles']", "Reviewer")
    refute has_element?(view, "#auth-user-table tbody td[data-label='Roles']", "Auditor")
    assert role_ids(user) == Enum.sort([kept.id, added.id])
    assert {:ok, %{name: "New Username"}} = Auth.Accounts.authenticate(user.email, password)
    assert {:ok, _session} = Auth.Accounts.get_session_by_token(token)

    view |> element("#edit-auth-user-#{user.id}") |> render_click()

    render_submit(view, "save-user", %{
      "user" => %{"name" => "New Username", "email" => user.email}
    })

    refute has_element?(view, "#auth-user-modal")
    refute has_element?(view, "#auth-user-table tbody td[data-label='Roles']", "Editor")
    refute has_element?(view, "#auth-user-table tbody td[data-label='Roles']", "Reviewer")
    assert has_element?(view, "#auth-user-table tbody td[data-label='Roles']", "default user")
    assert role_ids(user) == [Auth.RBAC.get_role("default_user").id]
  end

  test "editing email keeps the password valid for the updated address", %{conn: conn} do
    user = auth_user!(email: "before-edit@example.test")
    password = "the existing password"
    {:ok, _} = Auth.Accounts.set_password(user, password)
    {:ok, %{token: token}} = Auth.Accounts.create_session(user)

    {:ok, view, _html} = live(conn, "/auth/rbac/users")
    view |> element("#edit-auth-user-#{user.id}") |> render_click()

    view
    |> form("#auth-user-form", user: %{email: "after-edit@example.test"})
    |> render_submit()

    assert has_element?(view, "#auth-user-table tbody tr", "after-edit@example.test")
    assert {:error, :not_found} = Auth.Accounts.get_session_by_token(token)
    assert {:error, :invalid_credentials} = Auth.Accounts.authenticate(user.email, password)
    assert {:ok, %{id: id}} = Auth.Accounts.authenticate("after-edit@example.test", password)
    assert id == user.id

    assert [%{action: "auth_user.update", target_id: ^id}] = Backplane.Admin.Audit.list()
  end

  test "changing a password validates separately and revokes existing sessions", %{conn: conn} do
    user = auth_user!(name: "User With Password")
    old_password = "the old password"
    new_password = "aaaaaaaa"
    {:ok, _} = Auth.Accounts.set_password(user, old_password)
    {:ok, %{token: token}} = Auth.Accounts.create_session(user)
    {:ok, role} = Auth.RBAC.create_role(%{name: "planner", label: "Planner"})
    {:ok, _} = Auth.RBAC.assign_user_role(user, role)
    original_role_ids = role_ids(user)

    {:ok, view, _html} = live(conn, "/auth/rbac/users")
    view |> element("#change-auth-user-password-#{user.id}") |> render_click()

    assert has_element?(view, "dialog#auth-user-modal")
    assert has_element?(view, "#auth-user-password-form label", "New password")
    refute has_element?(view, "#auth-user-form")
    refute has_element?(view, "#auth-user-password-form [name='user[email]']")
    refute has_element?(view, "#auth-user-password-form [name='user[role_ids][]']")

    html =
      view
      |> form("#auth-user-password-form", user: %{password: "shorter"})
      |> render_submit()

    assert has_element?(view, "#auth-user-password-form input[aria-invalid='true']")
    refute html =~ "shorter"
    assert {:ok, _session} = Auth.Accounts.get_session_by_token(token)
    assert {:ok, _user} = Auth.Accounts.authenticate(user.email, old_password)
    assert Backplane.Admin.Audit.list() == []

    html =
      view
      |> form("#auth-user-password-form", user: %{password: new_password})
      |> render_submit()

    refute has_element?(view, "#auth-user-modal")
    refute html =~ new_password
    assert {:error, :not_found} = Auth.Accounts.get_session_by_token(token)
    assert {:error, :invalid_credentials} = Auth.Accounts.authenticate(user.email, old_password)

    assert {:ok, %{id: id, name: "User With Password"}} =
             Auth.Accounts.authenticate(user.email, new_password)

    assert id == user.id
    assert role_ids(user) == original_role_ids

    assert [%{action: "auth_user.change_password", target_id: ^id} = admin_event] =
             Backplane.Admin.Audit.list()

    assert [%{actor_type: "admin_ui", target_id: ^id} = auth_event] =
             Auth.Audit.list_events(event_type: "user.password_changed")

    refute inspect([admin_event, auth_event]) =~ new_password
    refute inspect([admin_event, auth_event]) =~ old_password
  end

  test "the password form can set the first password for an existing user", %{conn: conn} do
    user = auth_user!([])
    new_password = "the first account password"
    assert {:error, :invalid_credentials} = Auth.Accounts.authenticate(user.email, new_password)

    {:ok, view, _html} = live(conn, "/auth/rbac/users")
    view |> element("#change-auth-user-password-#{user.id}") |> render_click()

    view
    |> form("#auth-user-password-form", user: %{password: new_password})
    |> render_submit()

    refute has_element?(view, "#auth-user-modal")
    assert {:ok, %{id: id}} = Auth.Accounts.authenticate(user.email, new_password)
    assert id == user.id
  end

  test "RBAC roles page lists roles and their configured scopes", %{conn: conn} do
    scope!("gsmlg:read")
    {:ok, role} = Auth.RBAC.create_role(%{name: "operator", label: "Operator"})
    {:ok, _role_scope} = Auth.RBAC.assign_role_scope(role, "gsmlg:read")

    {:ok, _view, html} = live(conn, "/auth/rbac/roles")

    assert html =~ "RBAC Roles"
    assert html =~ "Operator"
    assert html =~ "operator"
    assert html =~ "gsmlg:read"
    assert html =~ "Custom"
    refute html =~ "Built-in Roles"
  end

  test "RBAC roles page adds a role from a modal", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/auth/rbac/roles")

    assert has_element?(view, "table#auth-role-table thead th", "Role")
    assert has_element?(view, "#auth-role-table td[data-label=Role]", "default user")
    assert has_element?(view, "#auth-role-table td[data-label=Name]", "default_user")
    refute has_element?(view, "#auth-role-table td[data-label=Role]", "default_user")
    refute has_element?(view, "#auth-role-form")
    view |> element("#add-auth-role", "Add") |> render_click()

    assert has_element?(view, "dialog#auth-role-modal")
    assert has_element?(view, "#auth-role-form input[name='role[name]']")
    assert has_element?(view, "#auth-role-form input[name='role[label]']")
    assert has_element?(view, "#auth-role-form button[type='submit']", "Save")
    assert has_element?(view, "#cancel-auth-role", "Cancel")
    refute has_element?(view, "#auth-role-form [name='role[scope]']")

    render_hook(view, "cancel", %{})
    refute has_element?(view, "#auth-role-modal")
    assert Auth.RBAC.get_role("reporter") == nil

    view |> element("#add-auth-role") |> render_click()

    view
    |> form("#auth-role-form", role: %{name: "reporter", label: "Reporter"})
    |> render_submit()

    refute has_element?(view, "#auth-role-modal")
    assert has_element?(view, "#auth-role-table tbody tr", "Reporter")
    assert %{id: id, name: "reporter", label: "Reporter"} = Auth.RBAC.get_role("reporter")
    assert [%{action: "auth_role.create", target_id: ^id}] = Backplane.Admin.Audit.list()
  end

  test "RBAC assignments page lists user roles and their configured scopes", %{conn: conn} do
    user = auth_user!(email: "assigned@example.com", name: "Assigned User")
    scope!("gsmlg:read")
    scope!("gsmlg:write")
    {:ok, role} = Auth.RBAC.create_role(%{name: "publisher", label: "Publisher"})
    {:ok, _role_scope} = Auth.RBAC.assign_role_scope(role, "gsmlg:read")
    {:ok, _role_scope} = Auth.RBAC.assign_role_scope(role, "gsmlg:write")
    {:ok, _user_role} = Auth.RBAC.assign_user_role(user, role)

    {:ok, _view, html} = live(conn, "/auth/rbac/assignments")

    assert html =~ "Role Assignments"
    assert html =~ "Assigned User"
    assert html =~ "assigned@example.com"
    assert html =~ "Publisher"
    assert html =~ "gsmlg:read"
    assert html =~ "gsmlg:write"
    refute html =~ "Operators assign roles"
  end

  test "RBAC assignments page assigns roles to users", %{conn: conn} do
    user = auth_user!(email: "assign-form@example.com", name: "Assign Form")
    scope!("reports:read")
    {:ok, role} = Auth.RBAC.create_role(%{name: "report-viewer", label: "Report Viewer"})
    {:ok, _role_scope} = Auth.RBAC.assign_role_scope(role, "reports:read")

    {:ok, view, _html} = live(conn, "/auth/rbac/assignments")

    html =
      view
      |> form("#auth-assignment-form", %{
        "assignment" => %{"user_id" => user.id, "role_id" => role.id}
      })
      |> render_submit()

    assert html =~ "Assign Form"
    assert html =~ "Report Viewer"
    assert html =~ "reports:read"
  end

  defp auth_user!(attrs) do
    attrs =
      attrs
      |> Keyword.put_new(:email, "user-#{unique()}@example.com")
      |> Keyword.put_new(:name, "Test User")
      |> Map.new()

    {:ok, user} = Auth.Accounts.create_user(attrs)
    user
  end

  defp role_ids(user) do
    Auth.RBAC.list_user_roles()
    |> Enum.filter(&(&1.user_id == user.id))
    |> Enum.map(& &1.role_id)
    |> Enum.sort()
  end

  defp oauth_client!(attrs) do
    attrs =
      attrs
      |> Keyword.put_new(:name, "Test OAuth Client")
      |> Keyword.put_new(:redirect_uris, ["https://client.example.test/oauth/callback"])
      |> Keyword.put_new(:scopes, ["openid", "profile", "email"])
      |> Keyword.put_new(:confidential, true)
      |> Keyword.put_new(:pkce, true)
      |> Map.new()

    case Auth.OAuth.create_client(attrs) do
      {:ok, %{client: client}} -> Auth.OAuth.get_client(client.id)
      {:ok, client} -> Auth.OAuth.get_client(client.id)
    end
  end

  defp scope!(name, attrs \\ []) do
    Auth.OAuth.get_scope(name) ||
      create_scope!(name, attrs)
  end

  defp create_scope!(name, attrs) do
    attrs =
      attrs
      |> Keyword.put_new(:name, name)
      |> Keyword.put_new(:label, name)
      |> Keyword.put_new(:public, true)
      |> Map.new()

    {:ok, scope} = Auth.OAuth.create_scope(attrs)
    scope
  end

  defp require_https_resource_origins do
    previous_api_url = Application.get_env(:backplane, :api_url)

    previous_override =
      Application.get_env(:backplane_auth, :allow_insecure_resource_origins)

    on_exit(fn ->
      restore_env(:backplane, :api_url, previous_api_url)

      restore_env(
        :backplane_auth,
        :allow_insecure_resource_origins,
        previous_override
      )
    end)

    Application.put_env(:backplane, :api_url, "http://backplane.example.test:4220")
    Application.put_env(:backplane_auth, :allow_insecure_resource_origins, false)
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  defp prime_client_cache(client_id) do
    on_exit(fn ->
      ClientStore.invalidate(%Backplane.Oauth.Client{id: client_id})
    end)

    BorutaClients.get_client(client_id)
  end

  defp scope_names(scopes), do: scopes |> Enum.map(& &1.name) |> Enum.sort()

  defp unique, do: System.unique_integer([:positive])
end
