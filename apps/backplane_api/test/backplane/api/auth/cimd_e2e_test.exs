defmodule Backplane.Api.Auth.CIMDE2ETest do
  use Backplane.Api.ConnCase, async: false

  import Backplane.Auth.Fixtures

  alias Backplane.Auth.{CIMD, OAuth, RBAC, Resources}
  alias Backplane.Oauth.Ecto.Token
  alias Backplane.Registry.ToolRegistry
  alias Backplane.Repo

  @client_id "https://cimd-client.example.test/oauth/client.json"
  @redirect_uri "https://cimd-client.example.test/oauth/callback"
  @scopes ["openid", "cimd_e2e::probe"]
  @password "correct horse battery staple"

  setup do
    previous = Application.get_env(:backplane_auth, CIMD)
    tools = :ets.tab2list(:backplane_tools)

    on_exit(fn ->
      if previous do
        Application.put_env(:backplane_auth, CIMD, previous)
      else
        Application.delete_env(:backplane_auth, CIMD)
      end

      :ets.delete_all_objects(:backplane_tools)
      :ets.insert(:backplane_tools, tools)
    end)

    Application.put_env(:backplane_auth, CIMD,
      sources: %{@client_id => %{resources: [:mcp], scopes: @scopes}},
      resolver: fn "cimd-client.example.test" -> {:ok, [{93, 184, 216, 34}]} end,
      adapter: {HTTP.Test, :cimd_e2e}
    )

    HTTP.Test.verify_on_exit!()

    HTTP.Test.expect(:cimd_e2e, fn _request ->
      HTTP.Test.json(%{
        "client_id" => @client_id,
        "client_name" => "CIMD Integration Client",
        "redirect_uris" => [@redirect_uri],
        "token_endpoint_auth_method" => "none",
        "grant_types" => ["authorization_code", "refresh_token"]
      })
    end)

    ToolRegistry.register_managed("cimd_e2e", [
      %{
        name: "cimd_e2e::probe",
        description: "Integration test tool",
        input_schema: %{"type" => "object"},
        handler: fn _args -> {:ok, %{"check" => true}} end
      }
    ])

    user = auth_user_fixture!(password: @password)
    grant_scopes!(user)

    {:ok, user: user}
  end

  test "URL client completes discovery, authorization, MCP access, and introspection", %{
    conn: conn,
    user: user
  } do
    assert conn
           |> get("/.well-known/oauth-authorization-server")
           |> json_response(200)
           |> Map.fetch!("client_id_metadata_document_supported")

    verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    code = authorize_with_consent(conn, user, verifier)
    issued = exchange(conn, code, verifier)
    access_token = issued["access_token"]

    assert {:ok, %{"aud" => @client_id, "sub" => sub, "nonce" => "cimd-nonce"}} =
             Joken.peek_claims(issued["id_token"])

    assert sub == user.id

    assert {:ok, %{"client_id" => @client_id, "aud" => audience}} =
             Joken.peek_claims(access_token)

    assert audience == Resources.uri(:mcp)
    row = Repo.get_by!(Token, type: "access_token", value: access_token)
    assert {:ok, _uuid} = Ecto.UUID.cast(row.client_id)
    assert OAuth.get_client(row.client_id).public_identifier == @client_id

    initialized = mcp_request(conn, access_token, "initialize")
    assert json_response(initialized, 200)["result"]["serverInfo"]["name"] == "backplane"
    assert [session_id] = get_resp_header(initialized, "mcp-session-id")

    tools =
      conn
      |> put_req_header("mcp-session-id", session_id)
      |> mcp_request(access_token, "tools/list")
      |> json_response(200)

    assert Enum.map(tools["result"]["tools"], & &1["name"]) == ["cimd_e2e::probe"]

    introspector = oauth_client_fixture!(scopes: ["openid"], confidential: true)
    credentials = Base.encode64("#{introspector.id}:#{introspector.plaintext_secret}")

    inspected =
      conn
      |> recycle()
      |> put_req_header("authorization", "Basic #{credentials}")
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> post("/oauth/introspect", URI.encode_query(%{"token" => access_token}))
      |> json_response(200)

    assert %{"active" => true, "client_id" => @client_id, "aud" => ^audience} = inspected
  end

  defp authorize_with_consent(conn, user, verifier) do
    issued_challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)

    authorization =
      get(conn, "/oauth/authorize", %{
        "client_id" => @client_id,
        "redirect_uri" => @redirect_uri,
        "response_type" => "code",
        "scope" => Enum.join(@scopes, " "),
        "resource" => Resources.uri(:mcp),
        "state" => "cimd-state",
        "nonce" => "cimd-nonce",
        "code_challenge" => issued_challenge,
        "code_challenge_method" => "S256"
      })

    login = authorization |> recycle() |> get(redirected_to(authorization, 302))

    fields = hidden_fields(html_response(login, 200), "#login-form")

    signed_in =
      login
      |> recycle()
      |> post("/login", Map.merge(fields, %{"email" => user.email, "password" => @password}))

    consent = signed_in |> recycle() |> get(redirected_to(signed_in, 303))
    consent_html = html_response(consent, 200)
    assert consent_html =~ "CIMD Integration Client"
    assert consent_html =~ "cimd_e2e::probe"
    fields = hidden_fields(consent_html, "#oauth-consent-form")

    callback =
      consent
      |> recycle()
      |> post("/oauth/consent", Map.put(fields, "decision", "allow"))
      |> redirected_to(302)
      |> URI.parse()

    assert URI.to_string(%{callback | query: nil}) == @redirect_uri
    query = URI.decode_query(callback.query)
    assert query["state"] == "cimd-state"
    assert query["iss"] == Backplane.WebOrigins.api_base_url()
    Map.fetch!(query, "code")
  end

  defp hidden_fields(html, selector) do
    html
    |> Floki.parse_document!()
    |> Floki.find(selector <> " input[type=hidden]")
    |> Map.new(fn input ->
      {[name], [value]} = {Floki.attribute(input, "name"), Floki.attribute(input, "value")}
      {name, value}
    end)
  end

  defp exchange(conn, code, verifier) do
    params =
      URI.encode_query(%{
        "grant_type" => "authorization_code",
        "client_id" => @client_id,
        "code" => code,
        "redirect_uri" => @redirect_uri,
        "code_verifier" => verifier,
        "resource" => Resources.uri(:mcp)
      })

    conn
    |> recycle()
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> post("/oauth/token", params)
    |> json_response(200)
  end

  defp mcp_request(conn, access_token, method) do
    request =
      Formata.JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => %{}})

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer #{access_token}")
    |> post("/mcp", request)
  end

  defp grant_scopes!(user) do
    assert {:ok, role} = RBAC.create_role(%{name: "cimd-test", label: "CIMD test role"})

    Enum.each(@scopes, fn scope ->
      OAuth.get_scope(scope) ||
        OAuth.create_scope(%{name: scope, label: scope, public: true})

      assert {:ok, _} = RBAC.assign_role_scope(role, scope)
    end)

    assert {:ok, _} = RBAC.assign_user_role(user, role)
  end
end
