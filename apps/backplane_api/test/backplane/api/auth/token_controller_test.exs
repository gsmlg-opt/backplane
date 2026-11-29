defmodule Backplane.Api.Auth.TokenControllerTest do
  use Backplane.Api.ConnCase, async: false

  import Backplane.Auth.Fixtures

  alias Backplane.Auth
  alias Backplane.Auth.Resources
  alias Backplane.Oauth.Ecto.{RefreshFamily, Token}
  alias Backplane.Repo

  defmodule LineageErrorTokenGenerator do
    @behaviour Backplane.Oauth.TokenGenerator

    @impl true
    def generate(:access_token, %{type: "access_token"}) do
      raise Backplane.Auth.TokenResources.LineageError
    end

    def generate(type, token),
      do: Backplane.Auth.AccessTokenGenerator.generate(type, token)

    @impl true
    def secret(client), do: Backplane.Auth.AccessTokenGenerator.secret(client)
  end

  defmodule ObservedTokenGenerator do
    @behaviour Backplane.Oauth.TokenGenerator

    @impl true
    def generate(:access_token, %{type: "access_token"} = token) do
      token =
        case Process.get(__MODULE__) do
          :wrong_audience -> %{token | previous_code: nil, previous_token: nil}
          _ -> token
        end

      value = Backplane.Auth.AccessTokenGenerator.generate(:access_token, token)
      send(self(), {:generated_access_token, value})
      value
    end

    def generate(type, token), do: Backplane.Auth.AccessTokenGenerator.generate(type, token)

    @impl true
    def secret(client), do: Backplane.Auth.AccessTokenGenerator.secret(client)
  end

  test "rejects unsupported grants", %{conn: conn} do
    body =
      conn
      |> post("/oauth/token", %{"grant_type" => "password"})
      |> json_response(400)

    assert body["error"] == "unsupported_grant_type"
  end

  test "rejects invalid confidential client credentials", %{conn: conn} do
    client = confidential_client!()

    body =
      conn
      |> put_basic_auth(client.id, "wrong-secret")
      |> post("/oauth/token", %{
        "grant_type" => "refresh_token",
        "refresh_token" => "missing"
      })
      |> json_response(401)

    assert body["error"] == "invalid_client"
  end

  test "mapped authorization code requires one exact resource and binds the issued access token",
       %{conn: conn} do
    {user, client} = resource_subject!(:mcp)
    {code, verifier} = authorization_code!(user, client, :mcp)

    response =
      conn
      |> exchange_code(client, code, verifier, [{"resource", Resources.uri(:mcp)}])
      |> json_response(200)

    assert {:ok, claims} = Auth.Tokens.verify_access_token(response["access_token"])
    assert claims["aud"] == Resources.uri(:mcp)

    assert {:ok, %Token{value: value}, :mcp} =
             Auth.TokenResources.lookup_access_token(client.id, response["access_token"])

    assert value == response["access_token"]
  end

  test "mapped authorization code rejects omitted resource without consuming the code", %{
    conn: conn
  } do
    {user, client} = resource_subject!(:mcp)
    {code, verifier} = authorization_code!(user, client, :mcp)

    rejected =
      conn
      |> exchange_code(client, code, verifier, [])
      |> json_response(400)

    assert rejected["error"] == "invalid_target"

    accepted =
      conn
      |> recycle()
      |> exchange_code(client, code, verifier, [{"resource", Resources.uri(:mcp)}])
      |> json_response(200)

    assert accepted["access_token"]
  end

  test "mapped authorization code rejects mismatched resource without consuming the code", %{
    conn: conn
  } do
    {user, client} = resource_subject!(:mcp)
    {code, verifier} = authorization_code!(user, client, :mcp)

    rejected =
      conn
      |> exchange_code(client, code, verifier, [{"resource", Resources.uri(:v1)}])
      |> json_response(400)

    assert rejected["error"] == "invalid_target"

    accepted =
      conn
      |> recycle()
      |> exchange_code(client, code, verifier, [{"resource", Resources.uri(:mcp)}])
      |> json_response(200)

    assert accepted["access_token"]
  end

  test "mapped authorization code rejects repeated resource pairs before parser collapse", %{
    conn: conn
  } do
    {user, client} = resource_subject!(:mcp)
    {code, verifier} = authorization_code!(user, client, :mcp)

    for resources <- [
          [
            {"resource", Resources.uri(:mcp)},
            {"resource", Resources.uri(:mcp)}
          ],
          [
            {"resource", Resources.uri(:mcp)},
            {"resource", Resources.uri(:v1)}
          ]
        ] do
      body =
        conn
        |> recycle()
        |> exchange_code(client, code, verifier, resources)
        |> json_response(400)

      assert body["error"] == "invalid_target"
    end
  end

  test "wrong code verifier returns invalid_grant before every resource classification", %{
    conn: conn
  } do
    {user, client} = resource_subject!(:mcp)
    {code, correct_verifier} = authorization_code!(user, client, :mcp)
    wrong_verifier = verifier()

    for resources <- [
          [],
          [{"resource", Resources.uri(:mcp)}],
          [{"resource", Resources.uri(:v1)}],
          [
            {"resource", Resources.uri(:mcp)},
            {"resource", Resources.uri(:mcp)}
          ]
        ] do
      grant_conn =
        conn
        |> recycle()
        |> exchange_code(client, code, wrong_verifier, resources)

      raw_body = response(grant_conn, 400)
      body = Formata.JSON.decode!(raw_body)

      assert body["error"] == "invalid_grant"
      refute raw_body =~ code
      refute raw_body =~ Resources.uri(:mcp)
      refute raw_body =~ Resources.uri(:v1)
    end

    assert {:ok, %Token{revoked_at: nil}, :mcp} =
             Auth.TokenResources.lookup_code(client.id, code)

    accepted =
      conn
      |> recycle()
      |> exchange_code(client, code, correct_verifier, [
        {"resource", Resources.uri(:mcp)}
      ])
      |> json_response(200)

    assert accepted["access_token"]
  end

  test "known unmapped authorization code accepts omission and rejects a supplied resource", %{
    conn: conn
  } do
    user = auth_user_fixture!()
    client = oauth_client_fixture!(resources: [:mcp], scopes: ["openid"])
    {supplied_code, supplied_verifier} = authorization_code!(user, client, nil)

    rejected =
      conn
      |> exchange_code(client, supplied_code, supplied_verifier, [
        {"resource", Resources.uri(:mcp)}
      ])
      |> json_response(400)

    assert rejected["error"] == "invalid_target"

    {omitted_code, omitted_verifier} = authorization_code!(user, client, nil)

    accepted =
      conn
      |> recycle()
      |> exchange_code(client, omitted_code, omitted_verifier, [])
      |> json_response(200)

    assert accepted["access_token"]
  end

  test "mapped refresh inherits omission and accepts one exact resource", %{conn: conn} do
    {user, client} = resource_subject!(:mcp)
    original = issue_resource_token(conn, user, client, :mcp)

    inherited =
      conn
      |> recycle()
      |> refresh(client, original["refresh_token"], [])
      |> json_response(200)

    assert {:ok, inherited_claims} =
             Auth.Tokens.verify_access_token(inherited["access_token"])

    assert inherited_claims["aud"] == Resources.uri(:mcp)

    assert {:ok, %Token{}, :mcp} =
             Auth.TokenResources.lookup_access_token(client.id, inherited["access_token"])

    second_original = issue_resource_token(recycle(conn), user, client, :mcp)

    exact =
      conn
      |> recycle()
      |> refresh(client, second_original["refresh_token"], [
        {"resource", Resources.uri(:mcp)}
      ])
      |> json_response(200)

    assert {:ok, exact_claims} = Auth.Tokens.verify_access_token(exact["access_token"])
    assert exact_claims["aud"] == Resources.uri(:mcp)

    assert {:ok, %Token{}, :mcp} =
             Auth.TokenResources.lookup_access_token(client.id, exact["access_token"])
  end

  test "mapped refresh rejects cross-resource and repeated resource without consuming it", %{
    conn: conn
  } do
    {user, client} = resource_subject!(:mcp)
    original = issue_resource_token(conn, user, client, :mcp)

    cross_resource =
      conn
      |> recycle()
      |> refresh(client, original["refresh_token"], [
        {"resource", Resources.uri(:v1)}
      ])
      |> json_response(400)

    assert cross_resource["error"] == "invalid_target"

    repeated =
      conn
      |> recycle()
      |> refresh(client, original["refresh_token"], [
        {"resource", Resources.uri(:mcp)},
        {"resource", Resources.uri(:mcp)}
      ])
      |> json_response(400)

    assert repeated["error"] == "invalid_target"

    accepted =
      conn
      |> recycle()
      |> refresh(client, original["refresh_token"], [])
      |> json_response(200)

    assert accepted["access_token"]
  end

  test "reused mapped refresh with mismatched resource preserves the active token family", %{
    conn: conn
  } do
    assert_invalid_target_preserves_family(conn, [
      {"resource", Resources.uri(:v1)}
    ])
  end

  test "reused mapped refresh with repeated resource preserves the active token family", %{
    conn: conn
  } do
    assert_invalid_target_preserves_family(conn, [
      {"resource", Resources.uri(:mcp)},
      {"resource", Resources.uri(:mcp)}
    ])
  end

  test "unmapped refresh rejects a supplied resource", %{conn: conn} do
    user = auth_user_fixture!()
    client = oauth_client_fixture!(resources: [:mcp], scopes: ["openid"])
    {code, verifier} = authorization_code!(user, client, nil)

    original =
      conn
      |> exchange_code(client, code, verifier, [])
      |> json_response(200)

    body =
      conn
      |> recycle()
      |> refresh(client, original["refresh_token"], [
        {"resource", Resources.uri(:mcp)}
      ])
      |> json_response(400)

    assert body["error"] == "invalid_target"
  end

  test "unknown code and refresh credentials remain invalid_grant when resource is supplied", %{
    conn: conn
  } do
    client = oauth_client_fixture!(resources: [:mcp], scopes: ["openid"])

    code_body =
      conn
      |> exchange_code(client, "unknown-code", verifier(), [
        {"resource", Resources.uri(:mcp)}
      ])
      |> json_response(400)

    assert code_body["error"] == "invalid_grant"

    refresh_body =
      conn
      |> recycle()
      |> refresh(client, "unknown-refresh", [{"resource", Resources.uri(:mcp)}])
      |> json_response(400)

    assert refresh_body["error"] == "invalid_grant"
  end

  test "missing and structured grant credentials return JSON errors instead of crashing", %{
    conn: conn
  } do
    client = oauth_client_fixture!(resources: [:mcp], scopes: ["openid"])

    requests = [
      [
        {"grant_type", "authorization_code"},
        {"client_id", client.id},
        {"redirect_uri", hd(client.redirect_uris)},
        {"code_verifier", verifier()},
        {"resource", Resources.uri(:mcp)}
      ],
      [
        {"grant_type", "authorization_code"},
        {"client_id", client.id},
        {"code[bad]", "value"},
        {"redirect_uri", hd(client.redirect_uris)},
        {"code_verifier", verifier()},
        {"resource", Resources.uri(:mcp)}
      ],
      [
        {"grant_type", "refresh_token"},
        {"client_id", client.id},
        {"resource", Resources.uri(:mcp)}
      ],
      [
        {"grant_type", "refresh_token"},
        {"client_id", client.id},
        {"refresh_token[bad]", "value"},
        {"resource", Resources.uri(:mcp)}
      ]
    ]

    Enum.each(requests, fn pairs ->
      body =
        conn
        |> recycle()
        |> put_basic_auth(client.id, client.plaintext_secret)
        |> post_form(pairs)
        |> json_response(400)

      assert body["error"] == "invalid_request"
    end)
  end

  test "wrong confidential secret is rejected before mapping-dependent target checks", %{
    conn: conn
  } do
    {user, client} = resource_subject!(:mcp)
    {code, verifier} = authorization_code!(user, client, :mcp)

    code_body =
      conn
      |> exchange_code(%{client | plaintext_secret: "wrong-secret"}, code, verifier, [
        {"resource", Resources.uri(:v1)}
      ])
      |> json_response(401)

    assert code_body["error"] == "invalid_client"

    original = issue_resource_token(recycle(conn), user, client, :mcp)

    refresh_body =
      conn
      |> recycle()
      |> refresh(
        %{client | plaintext_secret: "wrong-secret"},
        original["refresh_token"],
        [{"resource", Resources.uri(:v1)}]
      )
      |> json_response(401)

    assert refresh_body["error"] == "invalid_client"
  end

  test "resource is accepted only from one form pair, not query or JSON", %{conn: conn} do
    {user, client} = resource_subject!(:mcp)
    {query_code, query_verifier} = authorization_code!(user, client, :mcp)

    query_body =
      conn
      |> put_basic_auth(client.id, client.plaintext_secret)
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> post(
        "/oauth/token?resource=#{URI.encode_www_form(Resources.uri(:mcp))}",
        URI.encode_query(code_pairs(client, query_code, query_verifier))
      )
      |> json_response(400)

    assert query_body["error"] == "invalid_target"

    {json_code, json_verifier} = authorization_code!(user, client, :mcp)

    json_body =
      conn
      |> recycle()
      |> put_basic_auth(client.id, client.plaintext_secret)
      |> put_req_header("content-type", "application/json")
      |> post(
        "/oauth/token",
        JSON.encode!(
          code_pairs(client, json_code, json_verifier)
          |> Map.new()
          |> Map.put("resource", Resources.uri(:mcp))
        )
      )
      |> json_response(400)

    assert json_body["error"] == "invalid_target"
  end

  test "LineageError is narrowly translated to JSON server_error without leaking the code", %{
    conn: conn
  } do
    {user, client} = resource_subject!(:mcp)
    {code, verifier} = authorization_code!(user, client, :mcp)

    with_token_generator(LineageErrorTokenGenerator, fn ->
      response =
        exchange_code(conn, client, code, verifier, [
          {"resource", Resources.uri(:mcp)}
        ])

      body = json_response(response, 500)
      assert body["error"] == "server_error"
      refute response(response, 500) =~ code
      refute response(response, 500) =~ "LineageError"
    end)

    assert_exchange_can_retry(conn, client, code, verifier)
  end

  test "audience verification failure rolls back consumption and the issued access row", %{
    conn: conn
  } do
    {user, client} = resource_subject!(:mcp)
    {code, verifier} = authorization_code!(user, client, :mcp)

    Process.put(ObservedTokenGenerator, :wrong_audience)

    with_token_generator(ObservedTokenGenerator, fn ->
      response = exchange_code(conn, client, code, verifier, [{"resource", Resources.uri(:mcp)}])
      body = json_response(response, 500)
      assert body["error"] == "server_error"
      refute Map.has_key?(body, "access_token")
    end)

    assert_failed_access_token_was_not_cached()
    assert_exchange_can_retry(conn, client, code, verifier)
  end

  test "binding failure rolls back consumption and the issued access row", %{conn: conn} do
    {user, client} = resource_subject!(:mcp)
    {code, verifier} = authorization_code!(user, client, :mcp)

    # Apply only to new rows so the authorization code's binding remains readable.
    Repo.query!("""
    ALTER TABLE oauth_token_resources
    ADD CONSTRAINT reject_test_mcp_binding CHECK (resource <> 'mcp') NOT VALID
    """)

    with_token_generator(ObservedTokenGenerator, fn ->
      response = exchange_code(conn, client, code, verifier, [{"resource", Resources.uri(:mcp)}])
      body = json_response(response, 500)
      assert body["error"] == "server_error"
      refute Map.has_key?(body, "access_token")
    end)

    Repo.query!("ALTER TABLE oauth_token_resources DROP CONSTRAINT reject_test_mcp_binding")
    assert_failed_access_token_was_not_cached()
    assert_exchange_can_retry(conn, client, code, verifier)
  end

  describe "endpoint resources" do
    setup do
      {:ok, endpoint} =
        Backplane.Endpoints.create(%{
          name: "chatgpt",
          mcp_enabled: true,
          mcp_prefixes: ["github"]
        })

      %{endpoint: endpoint, key: {:endpoint, "chatgpt", :mcp}}
    end

    test "code exchange binds the endpoint audience and refresh keeps it", %{conn: conn, key: key} do
      {user, client} = resource_subject!(:mcp)
      original = issue_resource_token(conn, user, client, key)

      assert {:ok, claims} = Auth.Tokens.verify_access_token(original["access_token"])
      assert claims["aud"] == Resources.uri(key)
      assert claims["aud"] == Backplane.WebOrigins.api_url("/endpoints/chatgpt/mcp")

      assert {:ok, %Token{}, ^key} =
               Auth.TokenResources.lookup_access_token(client.id, original["access_token"])

      introspection =
        conn
        |> recycle()
        |> put_basic_auth(client.id, client.plaintext_secret)
        |> post("/oauth/introspect", %{"token" => original["access_token"]})
        |> json_response(200)

      assert introspection["active"] == true
      assert introspection["aud"] == Resources.uri(key)

      inherited =
        conn
        |> recycle()
        |> refresh(client, original["refresh_token"], [])
        |> json_response(200)

      assert {:ok, inherited_claims} = Auth.Tokens.verify_access_token(inherited["access_token"])
      assert inherited_claims["aud"] == Resources.uri(key)

      exact =
        conn
        |> recycle()
        |> refresh(client, inherited["refresh_token"], [{"resource", Resources.uri(key)}])
        |> json_response(200)

      assert {:ok, %Token{}, ^key} =
               Auth.TokenResources.lookup_access_token(client.id, exact["access_token"])
    end

    test "endpoint-bound grants reject the root resource and vice versa", %{conn: conn, key: key} do
      {user, client} = resource_subject!(:mcp)
      {code, verifier} = authorization_code!(user, client, key)

      rejected =
        conn
        |> exchange_code(client, code, verifier, [{"resource", Resources.uri(:mcp)}])
        |> json_response(400)

      assert rejected["error"] == "invalid_target"

      accepted =
        conn
        |> recycle()
        |> exchange_code(client, code, verifier, [{"resource", Resources.uri(key)}])
        |> json_response(200)

      cross =
        conn
        |> recycle()
        |> refresh(client, accepted["refresh_token"], [{"resource", Resources.uri(:mcp)}])
        |> json_response(400)

      assert cross["error"] == "invalid_target"

      {root_code, root_verifier} = authorization_code!(user, client, :mcp)

      root_rejected =
        conn
        |> recycle()
        |> exchange_code(client, root_code, root_verifier, [{"resource", Resources.uri(key)}])
        |> json_response(400)

      assert root_rejected["error"] == "invalid_target"
    end

    test "a disabled endpoint resource is an invalid target", %{
      conn: conn,
      endpoint: endpoint,
      key: key
    } do
      {user, client} = resource_subject!(:mcp)
      {code, verifier} = authorization_code!(user, client, key)
      assert {:ok, _disabled} = Backplane.Endpoints.set_enabled(endpoint, false)

      rejected =
        conn
        |> exchange_code(client, code, verifier, [{"resource", Resources.uri(key)}])
        |> json_response(400)

      assert rejected["error"] == "invalid_target"
    end
  end

  describe "endpoint refresh after access changes" do
    test "refresh is refused once the endpoint is disabled or excludes the client", %{conn: conn} do
      {:ok, endpoint} =
        Backplane.Endpoints.create(%{
          name: "chatgpt",
          mcp_enabled: true,
          mcp_prefixes: ["github"]
        })

      key = {:endpoint, "chatgpt", :mcp}
      {user, client} = resource_subject!(:mcp)
      original = issue_resource_token(conn, user, client, key)

      assert {:ok, disabled} = Backplane.Endpoints.set_enabled(endpoint, false)

      refused =
        conn
        |> recycle()
        |> refresh(client, original["refresh_token"], [])
        |> json_response(400)

      assert refused["error"] == "invalid_target"

      assert {:ok, enabled} = Backplane.Endpoints.set_enabled(disabled, true)

      assert {:ok, _restricted} =
               Backplane.Endpoints.update(enabled, %{restrict_clients: true, oauth_client_ids: []})

      excluded =
        conn
        |> recycle()
        |> refresh(client, original["refresh_token"], [])
        |> json_response(400)

      assert excluded["error"] == "invalid_target"
    end
  end

  defp confidential_client! do
    assert {:ok, %{client: client}} =
             Auth.OAuth.create_client(%{
               name: "Token Test Client",
               redirect_uris: ["https://app.example.test/auth/callback"],
               scopes: ["openid"],
               confidential: true,
               pkce: true
             })

    client
  end

  defp put_basic_auth(conn, client_id, secret) do
    credentials = Base.encode64("#{client_id}:#{secret}")
    put_req_header(conn, "authorization", "Basic #{credentials}")
  end

  defp resource_subject!(resource) do
    user = auth_user_fixture!()

    client =
      oauth_client_fixture!(
        resources: [:mcp, :v1],
        scopes: ["github::*"],
        confidential: true,
        pkce: true
      )

    assert resource in [:mcp, :v1]
    name = "token-test-#{System.unique_integer([:positive])}"
    assert {:ok, role} = Auth.RBAC.create_role(%{name: name, label: name})
    assert {:ok, _} = Auth.RBAC.assign_role_scope(role, "github::*")
    assert {:ok, _} = Auth.RBAC.assign_user_role(user, role)
    {user, client}
  end

  defp authorization_code!(user, client, resource) do
    verifier = verifier()
    scope = if resource, do: "github::*", else: "openid"
    client_record = Auth.OAuth.get_client(client.id)
    oauth_client = Backplane.Oauth.Ecto.OauthMapper.to_oauth_schema(client_record)

    assert {:ok, value} =
             Repo.transact(fn ->
               user = Auth.Accounts.get_user(user.id)
               grant = Auth.Grants.allow!(user, client_record, resource, scope)

               assert {:ok, code} =
                        Backplane.Oauth.Ecto.Codes.create(%{
                          client: oauth_client,
                          resource_owner: nil,
                          redirect_uri: hd(client.redirect_uris),
                          sub: user.id,
                          scope: scope,
                          state: "state",
                          code_challenge: pkce_challenge(verifier),
                          code_challenge_method: "S256"
                        })

               if resource do
                 assert {:ok, _binding} =
                          Auth.TokenResources.bind_issued("code", client.id, code.value, resource)
               end

               assert {:ok, _snapshot} = Auth.Grants.snapshot(code.id, grant, user)
               {:ok, code.value}
             end)

    {value, verifier}
  end

  defp issue_resource_token(conn, user, client, resource) do
    {code, verifier} = authorization_code!(user, client, resource)

    conn
    |> exchange_code(client, code, verifier, [{"resource", Resources.uri(resource)}])
    |> json_response(200)
  end

  defp exchange_code(conn, client, code, verifier, resource_pairs) do
    conn
    |> put_basic_auth(client.id, client.plaintext_secret)
    |> post_form(code_pairs(client, code, verifier) ++ resource_pairs)
  end

  defp code_pairs(client, code, verifier) do
    [
      {"grant_type", "authorization_code"},
      {"client_id", client.id},
      {"code", code},
      {"redirect_uri", hd(client.redirect_uris)},
      {"code_verifier", verifier}
    ]
  end

  defp refresh(conn, client, refresh_token, resource_pairs) do
    conn
    |> put_basic_auth(client.id, client.plaintext_secret)
    |> post_form(
      [
        {"grant_type", "refresh_token"},
        {"client_id", client.id},
        {"refresh_token", refresh_token}
      ] ++ resource_pairs
    )
  end

  defp assert_invalid_target_preserves_family(conn, resource_pairs) do
    {user, client} = resource_subject!(:mcp)
    original = issue_resource_token(conn, user, client, :mcp)

    active =
      conn
      |> recycle()
      |> refresh(client, original["refresh_token"], [])
      |> json_response(200)

    active_token =
      Repo.get_by!(Token,
        type: "access_token",
        client_id: client.id,
        value: active["access_token"]
      )

    independent = issue_resource_token(recycle(conn), user, client, :mcp)

    reuse_conn =
      conn
      |> recycle()
      |> refresh(client, original["refresh_token"], resource_pairs)

    raw_body = response(reuse_conn, 400)
    assert Formata.JSON.decode!(raw_body)["error"] == "invalid_target"
    refute raw_body =~ original["refresh_token"]

    assert %Token{revoked_at: nil, refresh_token_revoked_at: nil} = Repo.reload!(active_token)
    assert {:ok, _claims} = Auth.Tokens.verify_access_token(active["access_token"])

    confirmed_replay =
      conn
      |> recycle()
      |> refresh(client, original["refresh_token"], [{"resource", Resources.uri(:mcp)}])
      |> json_response(400)

    assert confirmed_replay["error"] == "invalid_grant"

    revoked = Repo.reload!(active_token)
    assert %DateTime{} = revoked.revoked_at

    assert %RefreshFamily{revoked_at: %DateTime{}} =
             Repo.get!(RefreshFamily, active_token.family_id)

    assert {:error, :invalid_token} = Auth.Tokens.verify_access_token(active["access_token"])

    refused =
      conn
      |> recycle()
      |> refresh(client, active["refresh_token"], [])
      |> json_response(400)

    assert refused["error"] == "invalid_grant"
    assert {:ok, _claims} = Auth.Tokens.verify_access_token(independent["access_token"])
  end

  defp post_form(conn, pairs) do
    conn
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> post("/oauth/token", URI.encode_query(pairs))
  end

  defp verifier do
    32
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  defp pkce_challenge(verifier) do
    :sha256
    |> :crypto.hash(verifier)
    |> Base.url_encode64(padding: false)
  end

  defp assert_failed_access_token_was_not_cached do
    assert_receive {:generated_access_token, value}
    refute Repo.get_by(Token, value: value)
    assert {:error, "Not cached."} = Backplane.Oauth.Ecto.TokenStore.get(value: value)
  end

  defp assert_exchange_can_retry(conn, client, code, verifier) do
    assert {:ok, %Token{revoked_at: nil}, :mcp} = Auth.TokenResources.lookup_code(client.id, code)
    refute Repo.get_by(Token, previous_code: code)

    accepted =
      conn
      |> recycle()
      |> exchange_code(client, code, verifier, [{"resource", Resources.uri(:mcp)}])
      |> json_response(200)

    assert {:ok, claims} = Auth.Tokens.verify_access_token(accepted["access_token"])
    assert claims["aud"] == Resources.uri(:mcp)
  end

  defp with_token_generator(generator, fun) do
    oauth_config = Application.fetch_env!(:backplane_oauth, Backplane.Oauth)

    Application.put_env(
      :backplane_oauth,
      Backplane.Oauth,
      Keyword.put(oauth_config, :token_generator, generator)
    )

    try do
      fun.()
    after
      Application.put_env(:backplane_oauth, Backplane.Oauth, oauth_config)
    end
  end
end
