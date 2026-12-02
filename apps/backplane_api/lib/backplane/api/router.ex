defmodule Backplane.Api.Router do
  use Backplane.Api, :router

  forward("/mcp", Backplane.Transport.McpPlug)

  pipeline :public_browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {Backplane.Api.Layouts, :root})
    plug(:protect_from_forgery)
    plug(:put_secure_browser_headers)
  end

  pipeline :public_navigation do
    plug(:assign_account_link)
  end

  defp assign_account_link(conn, _opts) do
    case Backplane.Api.Auth.BrowserSession.current(conn) do
      {:ok, _, _} ->
        conn |> put_resp_header("cache-control", "no-store") |> assign(:signed_in, true)

      {:error, :login_required} ->
        assign(conn, :signed_in, false)
    end
  end

  pipeline :account_browser do
    plug(:put_secure_browser_headers, %{
      "cache-control" => "no-store",
      "referrer-policy" => "no-referrer"
    })
  end

  pipeline :apple_callback do
    plug(:accepts, ["html"])
    plug(:put_root_layout, html: {Backplane.Api.Layouts, :root})
  end

  pipeline :skills_api do
    plug(:accepts, ["json", "gz"])
  end

  pipeline :skill_protocol_api do
    plug(:accepts, ["json", "gz"])
    plug(Backplane.Api.SkillProtocolEvents, :capture)

    plug(Backplane.Auth.ResourceAuthPlug,
      resource: :skill_protocol,
      allow_client_bypass: ~w(GET HEAD),
      public_read: :skills,
      required_scope: {Backplane.Api.SkillProtocolAuthorization, :required_scope, []}
    )

    plug(Backplane.Api.SkillProtocolAuthorization)
  end

  pipeline :oauth_api do
    plug(:accepts, ["json"])
  end

  pipeline :plugin_api do
    plug(:accepts, ["json", "gz"])
  end

  pipeline :plugin_auth do
    plug(Backplane.Auth.ResourceAuthPlug,
      resource: :mcp,
      required_scope: {Backplane.Api.PluginAuthorization, :required_scope, []}
    )

    plug(Backplane.Api.PluginAuthorization)
  end

  pipeline :plugin_read_auth do
    plug(Backplane.Auth.ResourceAuthPlug,
      resource: :mcp,
      public_read: :plugins,
      required_scope: {Backplane.Api.PluginAuthorization, :required_scope, []}
    )

    plug(Backplane.Api.PluginAuthorization)
  end

  # Git upload-pack is a POST, so marketplace anonymous reads include that method.
  pipeline :marketplace_auth do
    plug(Backplane.Auth.ResourceAuthPlug,
      resource: :mcp,
      allow_client_bypass: true,
      public_read: :marketplace,
      public_read_methods: ~w(GET HEAD POST),
      required_scope: {Backplane.Api.PluginAuthorization, :required_scope, []}
    )

    plug(Backplane.Api.PluginAuthorization)
  end

  scope "/plugin-protocol/v1", Backplane.Api do
    pipe_through([:plugin_api, :plugin_read_auth])
    get("/catalog", PluginController, :catalog)
    get("/resolve", PluginController, :resolve)
    get("/artifacts/:digest", PluginController, :artifact)
    get("/plugins", PluginController, :plugins)
    get("/plugins/:id/releases", PluginController, :releases)
  end

  scope "/plugin-protocol/v1", Backplane.Api do
    pipe_through([:plugin_api, :plugin_auth])
    post("/releases", PluginController, :import)
    post("/compose", PluginController, :compose)
    post("/releases/:id/publish", PluginController, :publish)
    get("/sources", PluginController, :sources)
    post("/sources", PluginController, :create_source)
    patch("/sources/:id", PluginController, :update_source)
    delete("/sources/:id", PluginController, :delete_source)
    post("/sources/:id/sync", PluginController, :sync_source)
    get("/installations", PluginController, :installations)
    post("/installations", PluginController, :set_desired)
    post("/installations/:id/report", PluginController, :report)
  end

  scope "/marketplaces/:repository", Backplane.Api do
    pipe_through(:marketplace_auth)
    get("/info/refs", MarketplaceController, :advertise)
    post("/git-upload-pack", MarketplaceController, :upload)
  end

  scope "/marketplaces/:slug", Backplane.Api do
    pipe_through(:marketplace_auth)
    get("/plugin-protocol/v1/catalog", MarketplaceController, :catalog)
    get("/plugin-protocol/v1/resolve", MarketplaceController, :resolve)
    get("/plugin-protocol/v1/artifacts/:digest", MarketplaceController, :artifact)
  end

  scope "/marketplaces/:slug/:client", Backplane.Api do
    pipe_through(:marketplace_auth)
    get("/info/refs", MarketplaceController, :legacy_git)
    post("/git-upload-pack", MarketplaceController, :legacy_git)
    get("/plugin-protocol/v1/catalog", MarketplaceController, :catalog)
    get("/plugin-protocol/v1/resolve", MarketplaceController, :resolve)
    get("/plugin-protocol/v1/artifacts/:digest", MarketplaceController, :artifact)
  end

  scope "/", Backplane.Api do
    pipe_through([:public_browser, :public_navigation])

    get("/", PageController, :home)
    get("/docs", PageController, :docs)
    get("/docs/:section", PageController, :docs)
  end

  scope "/", Backplane.Api do
    pipe_through([:public_browser, :account_browser])

    get("/login", Auth.LoginController, :new)
    post("/login", Auth.LoginController, :create)
    post("/logout", Auth.LoginController, :delete)
    get("/login/mfa", Auth.LoginController, :new_mfa)
    post("/login/mfa", Auth.LoginController, :verify_mfa)
    get("/reauthenticate", Auth.LoginController, :new_reauth)
    post("/reauthenticate", Auth.LoginController, :create)
    get("/register", Auth.LifecycleController, :new_registration)
    post("/register", Auth.LifecycleController, :register)
    get("/invitations/:token", Auth.LifecycleController, :new_invitation)
    post("/invitations/:token", Auth.LifecycleController, :accept_invitation)
    get("/email/verify/:token", Auth.LifecycleController, :confirm_email)
    post("/email/verify/:token", Auth.LifecycleController, :verify_email)
    get("/password/forgot", Auth.LifecycleController, :new_recovery)
    post("/password/forgot", Auth.LifecycleController, :send_recovery)
    get("/password/reset/:token", Auth.LifecycleController, :new_reset)
    post("/password/reset/:token", Auth.LifecycleController, :reset)

    get("/account", Auth.AccountController, :show)
    get("/account/profile", Auth.AccountController, :profile)
    post("/account/profile", Auth.AccountController, :update_profile)
    post("/account/profile/verify-email", Auth.AccountController, :resend_verification)
    post("/account/profile/email", Auth.AccountController, :change_email)
    get("/account/security", Auth.AccountController, :security)
    post("/account/security/password", Auth.AccountController, :change_password)
    post("/account/security/totp", Auth.AccountController, :enroll_totp)
    post("/account/security/totp/confirm", Auth.AccountController, :confirm_totp)
    post("/account/security/totp/cancel", Auth.AccountController, :cancel_totp)
    post("/account/security/totp/disable", Auth.AccountController, :disable_totp)
    post("/account/security/recovery-codes", Auth.AccountController, :regenerate_codes)
    get("/account/identities", Auth.AccountController, :identities)
    get("/account/sessions", Auth.AccountController, :sessions)
    post("/account/sessions/revoke-others", Auth.AccountController, :revoke_other_sessions)
    post("/account/sessions/revoke-all", Auth.AccountController, :revoke_all_sessions)
    post("/account/sessions/:id/revoke", Auth.AccountController, :revoke_session)
    get("/account/applications", Auth.AccountController, :applications)
    post("/account/applications/revoke-all", Auth.AccountController, :revoke_all_grants)
    post("/account/applications/:id/revoke", Auth.AccountController, :revoke_grant)

    get("/oauth/authorize", Auth.AuthorizeController, :authorize)
    get("/oauth/consent", Auth.ConsentController, :show)
    post("/oauth/consent", Auth.ConsentController, :decide)
    get("/oauth/login", Auth.LoginController, :new)
    post("/oauth/login", Auth.LoginController, :create)
    post("/oauth/logout", Auth.LoginController, :delete)
  end

  scope "/", Backplane.Api do
    pipe_through(:oauth_api)

    get(
      "/.well-known/openid-configuration",
      Auth.DiscoveryController,
      :openid_configuration
    )

    get(
      "/.well-known/oauth-authorization-server",
      Auth.DiscoveryController,
      :authorization_server
    )

    get(
      "/.well-known/oauth-protected-resource/:resource",
      Auth.DiscoveryController,
      :protected_resource
    )

    get(
      "/.well-known/oauth-protected-resource/endpoints/:name/:feature",
      Auth.DiscoveryController,
      :protected_resource
    )

    get("/oauth/jwks", Auth.JwksController, :index)
    get("/oauth/userinfo", Auth.UserinfoController, :show)
    post("/oauth/register", Auth.RegistrationController, :create, log: false)
    post("/oauth/token", Auth.TokenController, :token)
    post("/oauth/introspect", Auth.IntrospectController, :introspect)
    post("/oauth/revoke", Auth.RevokeController, :revoke)
  end

  scope "/", Backplane.Api do
    pipe_through([:public_browser, :account_browser])

    post("/login/providers/:provider", Auth.FederationController, :start)
    get("/login/providers/:provider/callback", Auth.FederationController, :callback)
    get("/login/resume/:continuation", Auth.FederationController, :resume)
    get("/login/onboarding", Auth.FederationController, :onboarding)
    post("/login/onboarding", Auth.FederationController, :submit_onboarding)
    post("/account/identities/:id/unlink", Auth.FederationController, :unlink)
  end

  scope "/", Backplane.Api do
    pipe_through([:apple_callback, :account_browser])

    post("/login/providers/apple/callback", Auth.FederationController, :apple_callback)
  end

  scope "/" do
    pipe_through(:skills_api)

    forward("/host-agent", Backplane.Skills.HostAgentApiRouter)
    forward("/skills", Backplane.Skills.ApiRouter)
  end

  scope "/" do
    pipe_through(:skill_protocol_api)
    get("/skill-protocol/v1/events", Backplane.Api.SkillProtocolEvents, :upgrade)
    forward("/skill-protocol/v1", Backplane.Skills.ProtocolV1Router)
  end

  # An unmatched request can capture an account challenge URL in the raw path parameter.
  match(:*, "/*path", Backplane.Api.NotFoundPlug, [], log: false)
end
