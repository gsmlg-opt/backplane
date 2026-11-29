defmodule Backplane.Auth.DynamicRegistrationTest do
  use Backplane.Auth.DataCase, async: false

  alias Backplane.Auth.{Accounts, DynamicRegistration, OAuth, RateLimit, ResourceOwners, Tokens}
  alias Backplane.Oauth.{AuthorizationCodeRequest, Error}
  alias Backplane.Oauth.Ecto.{Codes, Exchange, OauthMapper, Token}
  alias Backplane.Repo

  test "operators manage unique profile names and disable future registrations" do
    refute DynamicRegistration.enabled?()
    assert {:ok, profile} = DynamicRegistration.create_profile(%{name: "  Native App "})
    assert profile.name == "Native App"
    assert DynamicRegistration.get_profile(profile.id) == profile
    assert DynamicRegistration.list_profiles() == [profile]
    assert DynamicRegistration.enabled?()

    assert {:error, changeset} = DynamicRegistration.create_profile(%{name: "Native App"})
    assert changeset.errors[:name]

    assert {:ok, renamed} = DynamicRegistration.update_profile(profile, %{"name" => "Renamed App"})
    assert {:error, :unapproved_client} = DynamicRegistration.register(metadata("Native App"))
    assert {:ok, %{"client_id" => id}} = DynamicRegistration.register(metadata(renamed.name))

    assert {:ok, %{enabled: false}} = DynamicRegistration.disable_profile(renamed)
    refute DynamicRegistration.enabled?()
    assert {:error, :unapproved_client} = DynamicRegistration.register(metadata(renamed.name))
    assert OAuth.get_enabled_client(id)
  end

  test "registration creates a public PKCE client with identity scope and no trusted permissions" do
    assert {:ok, profile} = DynamicRegistration.create_profile(%{name: "Connector"})

    params =
      Map.merge(metadata(profile.name), %{
        "grant_types" => ["refresh_token", "authorization_code"],
        "redirect_uris" => [
          "https://connector.example.test/callback",
          "http://127.0.0.1:49231/callback",
          "http://localhost:49232/callback",
          "http://[::1]:49233/callback"
        ],
        "scope" => "profile openid",
        "resources" => ["mcp"],
        "metadata" => %{"trusted_first_party" => true, "dcr_profile_id" => Ecto.UUID.generate()}
      })

    assert {:ok, result} = DynamicRegistration.register(params)
    assert result["client_name"] == profile.name
    assert result["redirect_uris"] == params["redirect_uris"]
    assert result["grant_types"] == ["authorization_code", "refresh_token"]
    assert result["response_types"] == ["code"]
    assert result["token_endpoint_auth_method"] == "none"
    assert is_integer(result["client_id_issued_at"])
    refute Map.has_key?(result, "client_secret")
    refute Map.has_key?(result, "registration_access_token")

    client = OAuth.get_client(result["client_id"])
    refute client.confidential
    assert client.pkce
    assert client.token_endpoint_auth_methods == ["none"]
    assert client.supported_grant_types == ["authorization_code", "refresh_token", "revoke"]
    assert Enum.sort(Enum.map(client.authorized_scopes, & &1.name)) == ["openid", "profile"]
    assert client.metadata["dcr_profile_id"] == profile.id
    refute Map.has_key?(client.metadata, "trusted_first_party")
    assert OAuth.client_resources(client) == []
  end

  test "unapproved names, arbitrary callbacks and unsupported client metadata cannot register" do
    assert {:ok, profile} = DynamicRegistration.create_profile(%{name: "Registered"})
    base = metadata(profile.name)
    initial_clients = length(OAuth.list_clients())

    assert {:error, :unapproved_client} = DynamicRegistration.register(metadata("Other"))
    assert {:error, :invalid_client_metadata} = DynamicRegistration.register(%{})

    for redirect <- [
          "https://*.example.test/callback",
          "https://app.example.test/callback#fragment",
          "https://user@app.example.test/callback",
          "http://external.example.test/callback",
          "http://sub.localhost/callback",
          "https://"
        ] do
      assert {:error, :invalid_redirect_uri} =
               DynamicRegistration.register(%{base | "redirect_uris" => [redirect]})
    end

    for {field, value} <- [
          {"grant_types", ["client_credentials"]},
          {"grant_types", ["refresh_token"]},
          {"response_types", ["token"]},
          {"token_endpoint_auth_method", "client_secret_basic"}
        ] do
      assert {:error, :invalid_client_metadata} =
               DynamicRegistration.register(Map.put(base, field, value))
    end

    assert {:error, :invalid_scope} =
             DynamicRegistration.register(Map.put(base, "scope", "openid llm::invoke"))

    assert length(OAuth.list_clients()) == initial_clients
  end

  test "an authorization-code-only client gets no refresh family and retains code lineage" do
    assert {:ok, profile} = DynamicRegistration.create_profile(%{name: "Code Only"})

    assert {:ok, %{"client_id" => id, "grant_types" => ["authorization_code"]}} =
             DynamicRegistration.register(metadata(profile.name))

    client = OAuth.get_client(id)
    {:ok, user} = Accounts.create_user(%{email: "registration-user@example.test"})
    {:ok, _key} = Tokens.ensure_active_signing_key()
    request = authorization_code_request(client, user)

    assert {:ok, %{token: token, id_token: id_token}} = Exchange.token(request, [])
    refute token.refresh_token
    refute token.family_id

    persisted = Repo.get!(Token, token.id)
    assert persisted.previous_code == request.code
    refute persisted.generation
    assert {:ok, claims} = Joken.peek_claims(id_token.value)
    assert claims["auth_time"] == 1_700_000_000
    assert claims["amr"] == ["pwd", "otp"]
    assert {:error, %Error{error: :invalid_grant}} = Exchange.token(request, [])
  end

  test "registration throttles repeated issue requests per profile" do
    assert {:ok, profile} = DynamicRegistration.create_profile(%{name: "Rate Limited"})

    for _ <- 1..20, do: assert(:ok = RateLimit.take("dcr-profile", profile.id, 20))

    assert {:error, :rate_limited} = DynamicRegistration.register(metadata(profile.name))
  end

  defp metadata(name) do
    %{
      "client_name" => name,
      "redirect_uris" => ["https://external.example.test/callback"]
    }
  end

  defp authorization_code_request(client, user) do
    verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    redirect_uri = hd(client.redirect_uris)

    owner = %{
      ResourceOwners.from_user(user)
      | authenticated_at: DateTime.from_unix!(1_700_000_000_000_000, :microsecond),
        authentication_methods: ["pwd", "otp"]
    }

    {:ok, code} =
      Codes.create(%{
        client: OauthMapper.to_oauth_schema(client),
        resource_owner: owner,
        redirect_uri: redirect_uri,
        sub: user.id,
        scope: "openid",
        state: nil,
        code_challenge: :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false),
        code_challenge_method: "S256"
      })

    %AuthorizationCodeRequest{
      client_id: client.id,
      client_authentication: %{type: "post", value: nil},
      code: code.value,
      redirect_uri: redirect_uri,
      code_verifier: verifier
    }
  end
end
