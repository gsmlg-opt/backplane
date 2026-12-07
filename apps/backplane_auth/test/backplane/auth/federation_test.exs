defmodule Backplane.Auth.FederationTest do
  use Backplane.Auth.DataCase, async: false

  alias Backplane.Accounts, as: ProviderConfig

  alias Backplane.Auth.{
    Accounts,
    Authentication,
    Federation,
    Identities,
    Lifecycle,
    MFA,
    RBAC,
    Transactions
  }

  alias Backplane.Auth.Schemas.{FederationAttempt, Identity, Session}

  @proxy {:http, "federation-proxy.test", 3128, []}
  @github "https://github.com"
  @google "https://accounts.google.com"
  @apple "https://appleid.apple.com"

  setup do
    saved = Application.get_env(:backplane_auth, :federation_http_options)

    Application.put_env(:backplane_auth, :federation_http_options,
      adapter: {HTTP.Test, __MODULE__}
    )

    on_exit(fn ->
      if saved,
        do: Application.put_env(:backplane_auth, :federation_http_options, saved),
        else: Application.delete_env(:backplane_auth, :federation_http_options)
    end)
  end

  test "GitHub exchanges a PKCE code and preserves local MFA for an existing identity" do
    provider = assign_proxy(provider("github", @github))
    user = user_with_identity(provider, "432", "example@example.test")
    require_totp(user)

    binding = Transactions.random()
    query = start("github", binding)
    state = query["state"]
    expected_challenge = query["code_challenge"]

    assert query["code_challenge_method"] == "S256"

    HTTP.Test.stub(__MODULE__, fn
      %{method: :post, url: %{host: "github.com"}} = request ->
        assert request.transport_options[:proxy] == @proxy
        form = URI.decode_query(IO.iodata_to_binary(request.body))
        assert form["code"] == "provider-code"
        assert challenge(form["code_verifier"]) == expected_challenge
        response(%{"access_token" => "synthetic-gh-access"})

      %{method: :get, url: %{host: "api.github.com", path: "/user"}} = request ->
        assert request.transport_options[:proxy] == @proxy
        response(%{"id" => 432, "email" => "ignored@example.test"})

      %{method: :get, url: %{host: "api.github.com", path: "/user/emails"}} = request ->
        assert request.transport_options[:proxy] == @proxy
        response([%{"email" => "example@example.test", "verified" => true, "primary" => true}])
    end)

    assert {:error, :invalid_callback} =
             Federation.callback("github", callback(state), Transactions.random())

    assert {:ok, handle} = Federation.callback("github", callback(state), binding)
    assert {:error, :invalid_callback} = Federation.callback("github", callback(state), binding)
    assert {:mfa_required, challenge} = Federation.resume(handle, binding, nil, %{})
    assert Authentication.mfa_pending?(challenge, binding)
    assert Repo.aggregate(Session, :count) == 0
    assert {:error, :invalid_callback} = Federation.resume(handle, binding, nil, %{})
  end

  test "Google discovery and signed ID token enforce nonce before allowing local MFA" do
    provider = assign_proxy(provider("google", @google))
    user = user_with_identity(provider, "google-id", "example@example.test")
    require_totp(user)

    binding = Transactions.random()
    bad_query = start("google", binding)
    stub_oidc(provider, "google-id", "wrong-nonce")

    assert {:error, :invalid_callback} =
             Federation.callback("google", callback(bad_query["state"]), binding)

    query = start("google", binding)
    stub_oidc(provider, "google-id", query["nonce"])
    assert {:ok, handle} = Federation.callback("google", callback(query["state"]), binding)
    assert {:mfa_required, _challenge} = Federation.resume(handle, binding, nil, %{})
    assert Repo.aggregate(Session, :count) == 0
  end

  test "Apple callback stores only a continuation until the original browser resumes and enters MFA" do
    provider = assign_proxy(provider("apple", @apple))
    user = user_with_identity(provider, "apple-id", "example@example.test")
    require_totp(user)

    binding = Transactions.random()
    query = start("apple", binding)
    assert query["response_mode"] == "form_post"
    ticket = %{"email" => "untrusted@example.test", "name" => %{"firstName" => "Example"}}

    stub_oidc(provider, "apple-id", query["nonce"])
    callback = Map.put(callback(query["state"]), "user", Formata.JSON.encode!(ticket))
    assert {:ok, handle} = Federation.callback("apple", callback, nil)
    assert Repo.aggregate(Session, :count) == 0
    refute Repo.one(FederationAttempt).payload =~ "synthetic"

    assert {:error, :invalid_callback} = Federation.resume(handle, nil, nil, %{})

    assert {:error, :invalid_callback} =
             Federation.resume(handle, Transactions.random(), nil, %{})

    assert {:mfa_required, _challenge} = Federation.resume(handle, binding, nil, %{})
    assert Repo.aggregate(Session, :count) == 0
  end

  test "canonical identity unlink checks ownership and preserves the last sign-in method" do
    provider = provider("github", @github)
    user = user_with_identity(provider, "42", "user@example.test")
    other = user_with_identity(provider, "43", "other@example.test")
    [identity] = Identities.list(user)

    assert {:error, %Ecto.Changeset{}} =
             Identities.link(other, provider, %{issuer: provider.issuer, subject: "42"})

    assert Identities.get_by_subject(provider.issuer, "42").user_id == user.id
    assert {:error, :not_found} = Identities.unlink(other, identity.id)
    assert {:error, :last_sign_in_method} = Identities.unlink(user, identity.id)
    {:ok, _} = Accounts.set_password(user, "Demo-only-password-8675309")
    assert {:ok, _} = Identities.unlink(user, identity.id)
  end

  test "enabled identities that cannot sign in do not replace the last working identity" do
    github = provider("github", @github)
    user = user_with_identity(github, "42", "user@example.test")
    [working] = Identities.list(user)

    legacy = configured_provider("legacy", "https://legacy.example.test")
    apple = configured_provider("apple", @apple)
    google = configured_provider("google", @google)

    for {provider, issuer} <- [
          {legacy, legacy.issuer},
          {apple, @apple},
          {google, "https://prior.example.test"}
        ] do
      stale = insert_legacy_identity(user, provider, issuer)
      assert {:error, :last_sign_in_method} = Identities.unlink(user, working.id)
      Repo.delete!(stale)
    end

    assert {:ok, restricted} =
             ProviderConfig.update_auth_provider(google, %{
               allowed_email_domains: ["other.example"]
             })

    disallowed = insert_legacy_identity(user, restricted, @google)
    assert {:error, :last_sign_in_method} = Identities.unlink(user, working.id)
    Repo.delete!(disallowed)

    assert {:ok, google} =
             ProviderConfig.update_auth_provider(restricted, %{allowed_email_domains: []})

    insert_legacy_identity(user, google, @google)
    assert {:ok, _} = Identities.unlink(user, working.id)
  end

  test "new social identity needs verified email and an invitation in invitation mode" do
    provider = provider("github", @github)
    binding = Transactions.random()
    query = start("github", binding)
    stub_github(42, [])

    previous = Application.get_env(:backplane_auth, :mailbox)
    Application.put_env(:backplane_auth, :mailbox, self())
    on_exit(fn -> Application.put_env(:backplane_auth, :mailbox, previous) end)

    assert {:ok, callback} = Federation.callback("github", callback(query["state"]), binding)
    assert {:onboarding, handle} = Federation.resume(callback, binding, nil, %{})
    assert {:ok, %{provider_email: nil}} = Federation.onboarding(handle, binding)
    assert {:error, :invalid_callback} = Federation.onboarding(handle, Transactions.random())

    email = "new-user@example.test"
    assert {:ok, :queued} = Federation.send_onboarding_email(handle, binding, email)
    assert_receive {:backplane_account_mail, ^email, email_url}

    %{"attempt" => ^handle, "verification" => verification} =
      email_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert {:error, _reason} =
             Federation.finish_onboarding(handle, binding, verification, nil, %{})

    assert Repo.aggregate(Session, :count) == 0
    assert Identities.get_by_subject(@github, "42") == nil

    assert {:ok, :queued} = Lifecycle.invite(email)
    assert_receive {:backplane_account_mail, ^email, invite_url}
    invite = invite_url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()

    assert {:ok, %{user: user}} =
             Federation.finish_onboarding(handle, binding, verification, invite, %{})

    assert user.email == email
    assert user.email_verified_at
    assert Identities.get_by_subject(@github, "42").provider_id == provider.id

    assert {:error, :invalid_callback} =
             Federation.finish_onboarding(handle, binding, verification, invite, %{})
  end

  test "social reauthentication requires a matching account and a local second factor" do
    provider = provider("github", @github)
    user = user_with_identity(provider, "42", "user@example.test")
    _other = user_with_identity(provider, "43", "other@example.test")
    now = DateTime.utc_now()

    {:ok, %{session: session, token: token}} =
      Accounts.create_session(user, %{
        authenticated_at: now,
        primary_authenticated_at: now,
        amr: ["github"]
      })

    binding = Transactions.random()
    {:ok, login} = Authentication.start_reauth(binding, session, "/account/security")
    query = start("github", binding, login)
    stub_github(43, [])
    assert {:ok, callback} = Federation.callback("github", callback(query["state"]), binding)

    assert {:error, :identity_unavailable} =
             Federation.resume(callback, binding, session, %{previous_token: token})

    query = start("github", binding, login)
    stub_github(42, [])
    assert {:ok, callback} = Federation.callback("github", callback(query["state"]), binding)

    assert {:error, :reauthenticate} =
             Federation.resume(callback, binding, session, %{previous_token: token})
  end

  test "provider management works with a single federated user in the admin role" do
    provider = provider("github", @github)
    admin = user_with_identity(provider, "42", "admin@example.test")
    require_totp(admin)
    RBAC.seed_system_roles()
    assert {:ok, _} = RBAC.assign_user_role(admin, RBAC.get_role("admin"))

    assert {:ok, %{client_id: "replacement"} = provider} =
             ProviderConfig.update_auth_provider(provider, %{client_id: "replacement"})

    assert {:ok, provider} =
             ProviderConfig.rotate_auth_provider_secret(provider, "replacement-secret")

    assert {:ok, %{enabled: false}} =
             ProviderConfig.update_auth_provider(provider, %{enabled: false})
  end

  defp configured_provider(slug, issuer) do
    {:ok, provider} =
      ProviderConfig.create_auth_provider(%{
        slug: slug,
        name: slug,
        kind: "oidc",
        issuer: issuer,
        client_id: "synthetic-#{slug}",
        client_secret: "synthetic-provider-credential"
      })

    provider
  end

  defp insert_legacy_identity(user, provider, issuer) do
    Repo.insert!(%Identity{
      user_id: user.id,
      provider_id: provider.id,
      issuer: issuer,
      subject: "legacy-#{user.id}"
    })
  end

  defp require_totp(user) do
    Repo.insert!(%MFA.Factor{
      user_id: user.id,
      confirmed_at: DateTime.utc_now(),
      secret: Backplane.Settings.Encryption.encrypt(:crypto.strong_rand_bytes(20))
    })
  end

  defp user_with_identity(provider, subject, email) do
    {:ok, user} = Accounts.create_user(%{email: email})

    {:ok, _identity} =
      Identities.link(user, provider, %{issuer: provider.issuer, subject: subject})

    user
  end

  defp assign_proxy(provider) do
    proxy =
      Repo.insert!(%Backplane.OutboundProxies{
        name: "federation",
        url: "http://federation-proxy.test:3128"
      })

    {:ok, provider} =
      ProviderConfig.update_auth_provider(provider, %{outbound_proxy_id: proxy.id})

    provider
  end

  defp provider(slug, issuer) do
    {_meta, private_key} = JOSE.JWK.to_pem(JOSE.JWK.generate_key({:ec, "P-256"}))

    {:ok, provider} =
      ProviderConfig.create_auth_provider(%{
        slug: slug,
        name: slug,
        kind: if(slug == "github", do: "oauth2", else: "oidc"),
        issuer: issuer,
        client_id: "sample-#{slug}",
        client_secret: if(slug == "apple", do: private_key, else: "synthetic-provider-secret"),
        metadata: %{"team_id" => "SAMPLE1234", "key_id" => "SAMPLE1234"}
      })

    provider
  end

  defp start(slug, binding) do
    {:ok, login} = Authentication.start_login(binding, nil)
    start(slug, binding, login)
  end

  defp start(slug, binding, login) do
    {:ok, redirect} = Federation.start(slug, binding, login)
    redirect |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
  end

  defp challenge(verifier),
    do: :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)

  defp callback(state), do: %{"state" => state, "code" => "provider-code"}

  defp stub_github(id, emails) do
    HTTP.Test.stub(__MODULE__, fn
      %{method: :post, url: %{host: "github.com"}} ->
        response(%{"access_token" => "synthetic-gh-access"})

      %{method: :get, url: %{host: "api.github.com", path: "/user"}} ->
        response(%{"id" => id})

      %{method: :get, url: %{host: "api.github.com", path: "/user/emails"}} ->
        response(emails)
    end)
  end

  defp stub_oidc(provider, subject, nonce) do
    jwk = JOSE.JWK.generate_key({:rsa, 2048})
    {_, public_key} = jwk |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()
    now = System.system_time(:second)

    claims = %{
      "iss" => provider.issuer,
      "sub" => subject,
      "aud" => provider.client_id,
      "nonce" => nonce,
      "exp" => now + 300,
      "iat" => now,
      "email" => "example@example.test",
      "email_verified" => true
    }

    {_, jwt} =
      jwk |> JOSE.JWT.sign(%{"alg" => "RS256", "kid" => "test"}, claims) |> JOSE.JWS.compact()

    HTTP.Test.stub(__MODULE__, fn
      %{url: %{path: "/.well-known/openid-configuration"}} = request ->
        assert request.transport_options[:proxy] == @proxy

        response(%{
          "issuer" => @google,
          "token_endpoint" => "https://oauth2.googleapis.com/token",
          "jwks_uri" => "https://www.googleapis.com/oauth2/v3/certs"
        })

      %{method: :post, url: %{path: path}} = request when path in ["/token", "/auth/token"] ->
        assert request.transport_options[:proxy] == @proxy
        response(%{"id_token" => jwt})

      %{method: :get, url: %{path: path}} = request
      when path in ["/oauth2/v3/certs", "/auth/keys"] ->
        assert request.transport_options[:proxy] == @proxy
        response(%{"keys" => [Map.put(public_key, "kid", "test")]})
    end)
  end

  defp response(payload), do: HTTP.Test.json(payload)
end
