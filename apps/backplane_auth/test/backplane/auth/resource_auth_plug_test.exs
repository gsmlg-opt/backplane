defmodule Backplane.Auth.ResourceAuthPlugTest do
  use Backplane.Auth.DataCase, async: false

  import Backplane.Auth.Fixtures
  import Plug.Conn
  import Plug.Test

  alias Backplane.Auth.{BearerChallenge, ResourceAuthPlug, Resources}
  alias Backplane.Clients

  setup do
    auth_token = Application.get_env(:backplane, :auth_token)
    auth_tokens = Application.get_env(:backplane, :auth_tokens)

    Application.delete_env(:backplane, :auth_token)
    Application.delete_env(:backplane, :auth_tokens)

    on_exit(fn ->
      restore_env(:auth_token, auth_token)
      restore_env(:auth_tokens, auth_tokens)
    end)

    :ok
  end

  test "authenticates a resource OAuth token without assigning a PAT client" do
    token = oauth_token!(:mcp, ["github::*"])

    conn =
      :post
      |> conn("/mcp")
      |> bearer(token.value)
      |> authenticate(:mcp)

    assert conn.status == nil

    assert conn.assigns.resource_auth == %{
             kind: :oauth,
             access_token_id: token.id,
             subject: token.sub,
             client_id: token.client_id,
             principal_metadata: %{},
             resource: :mcp,
             scopes: ["github::*"]
           }

    assert conn.assigns.tool_scopes == ["github::*"]
    refute Map.has_key?(conn.assigns, :client)
  end

  test "authenticates an active PAT and preserves its MCP assignments" do
    {client, token} = pat_fixture!(scopes: ["github::read"])

    conn =
      :post
      |> conn("/mcp")
      |> bearer(token)
      |> authenticate(:mcp)

    assert conn.status == nil
    assert conn.assigns.client.id == client.id
    assert conn.assigns.tool_scopes == ["github::read"]

    assert conn.assigns.resource_auth == %{
             kind: :client_token,
             subject: nil,
             client_id: client.id,
             principal_metadata: %{},
             resource: :mcp,
             scopes: ["github::read"]
           }
  end

  test "a retired configured shared token has no identity in open mode" do
    Application.put_env(:backplane, :auth_token, "legacy-secret")

    anonymous = conn(:post, "/mcp") |> bearer("legacy-secret") |> authenticate(:mcp)

    assert %{kind: :open, client_id: nil, subject: nil} = anonymous.assigns.resource_auth
    assert get_req_header(anonymous, "authorization") == []
    refute anonymous.halted
  end

  test "the main LLM resource checks client bypass even without explicit plug options" do
    pat_fixture!()
    assert :ok = Backplane.Settings.set(Clients.auth_bypass_key(), true)

    opts = %{resource: :v1, required_scope: "llm::invoke"}

    anonymous = ResourceAuthPlug.call(conn(:get, "/v1/models"), opts)
    assert %{kind: :open, resource: :v1} = anonymous.assigns.resource_auth

    oauth_client_fixture!(resources: [:v1], scopes: ["llm::invoke"])
    assert %{status: 401} = ResourceAuthPlug.call(conn(:get, "/v1/models"), opts)
  end

  test "accepts case-insensitive Bearer schemes" do
    {_client, token} = pat_fixture!()

    for scheme <- ["bearer", "BEARER"] do
      conn =
        :post
        |> conn("/mcp")
        |> put_req_header("authorization", "#{scheme} #{token}")
        |> authenticate(:mcp)

      assert conn.assigns.resource_auth.kind == :client_token
      refute conn.halted
    end
  end

  test "trims whitespace around Bearer credentials" do
    {_client, token} = pat_fixture!()

    conn =
      :post
      |> conn("/mcp")
      |> put_req_header("authorization", "Bearer  #{token} ")
      |> authenticate(:mcp)

    assert conn.assigns.resource_auth.kind == :client_token
    refute conn.halted
  end

  test "a PAT miss never falls back to the retired shared token" do
    pat_fixture!()
    Application.put_env(:backplane, :auth_token, "legacy-secret")

    conn =
      :post
      |> conn("/mcp")
      |> bearer("legacy-secret")
      |> authenticate(:mcp)

    assert conn.status == 401
    refute conn.assigns[:resource_auth]
    refute Map.has_key?(conn.assigns, :client)
  end

  test "uses open mode only when no authentication method is configured" do
    conn = conn(:post, "/mcp") |> authenticate(:mcp)

    assert conn.assigns.resource_auth == %{
             kind: :open,
             subject: nil,
             client_id: nil,
             principal_metadata: %{},
             resource: :mcp,
             scopes: ["*"],
             public_read: nil
           }

    assert conn.assigns.tool_scopes == ["*"]
  end

  test "does not fall through after a Backplane-signed wrong-audience token" do
    user = auth_user_fixture!()

    client =
      oauth_client_fixture!(
        resources: [:mcp, :v1],
        scopes: ["github::*", "llm::invoke"]
      )

    token = resource_access_token_fixture!(user, client, ["llm::invoke"], :v1)
    Application.put_env(:backplane, :auth_token, token.value)

    conn =
      :post
      |> conn("/mcp")
      |> bearer(token.value)
      |> authenticate(:mcp)

    assert conn.status == 401
    assert Formata.JSON.decode!(conn.resp_body)["error"] == "invalid_token"

    assert [challenge] = get_resp_header(conn, "www-authenticate")
    assert challenge =~ ~s(error="invalid_token")
    assert challenge =~ ~s(resource_metadata="#{Resources.metadata_uri(:mcp)}")
    refute conn.assigns[:resource_auth]
  end

  test "OAuth and PAT principals carry no client metadata" do
    user = auth_user_fixture!()

    oauth_client =
      oauth_client_fixture!(
        resources: [:mcp],
        scopes: ["memory::*"],
        metadata: %{"untrusted_extra" => "must-not-propagate"}
      )

    oauth_token = resource_access_token_fixture!(user, oauth_client, ["memory::*"], :mcp)

    oauth_conn =
      :post
      |> conn("/mcp")
      |> bearer(oauth_token.value)
      |> authenticate(:mcp)

    assert oauth_conn.assigns.resource_auth.principal_metadata == %{}

    {pat, pat_token} =
      pat_fixture!(
        scopes: ["memory::*"],
        metadata: %{"untrusted_extra" => "must-not-propagate"}
      )

    pat_conn =
      :post
      |> conn("/mcp")
      |> bearer(pat_token)
      |> authenticate(:mcp)

    assert pat_conn.assigns.resource_auth.client_id == pat.id

    assert pat_conn.assigns.resource_auth.principal_metadata == %{}
  end

  test "open resources strip credential headers before making the request anonymous" do
    for headers <- [
          [{"authorization", "Bearer placeholder"}],
          [{"x-api-key", "placeholder"}],
          [
            {"authorization", "Basic abc"},
            {"authorization", "Bearer placeholder"},
            {"x-api-key", "placeholder"},
            {"api-key", "placeholder"},
            {"x-goog-api-key", "placeholder"}
          ]
        ] do
      anonymous =
        conn(:get, "/v1/models")
        |> put_req_header("accept", "application/json")
        |> prepend_req_headers(headers)
        |> authenticate(:v1)

      assert %{kind: :open, client_id: nil, subject: nil} = anonymous.assigns.resource_auth
      assert anonymous.req_headers == [{"accept", "application/json"}]
      refute anonymous.halted
    end
  end

  test "a signed token for another resource has no identity on an open resource" do
    token = oauth_token!(:mcp, ["github::*"])

    anonymous = conn(:get, "/v1/models") |> bearer(token.value) |> authenticate(:v1)

    assert %{kind: :open, client_id: nil, subject: nil} = anonymous.assigns.resource_auth
    assert get_req_header(anonymous, "authorization") == []
    refute anonymous.halted
  end

  test "accepts x-api-key as a compatibility alias for the bearer token" do
    {client, token} = pat_fixture!(scopes: ["llm::models"])

    conn =
      :get
      |> conn("/v1/models")
      |> put_req_header("x-api-key", token)
      |> authenticate(:v1)

    assert conn.assigns.resource_auth.kind == :client_token
    assert conn.assigns.resource_auth.client_id == client.id
    refute conn.halted
  end

  test "rejects conflicting authorization and x-api-key credentials" do
    pat_fixture!()

    conn =
      :get
      |> conn("/v1/models")
      |> put_req_header("authorization", "Bearer first")
      |> put_req_header("x-api-key", "second")
      |> authenticate(:v1)

    assert conn.status == 401
    refute conn.assigns[:resource_auth]
  end

  test "rejects malformed, empty, and multiple authorization headers" do
    pat_fixture!()

    for headers <- [
          ["Basic abc"],
          ["Bearer"],
          ["Bearer   "],
          ["Bearer first", "Bearer second"]
        ] do
      conn =
        Enum.reduce(headers, conn(:post, "/mcp"), fn header, conn ->
          prepend_req_headers(conn, [{"authorization", header}])
        end)
        |> authenticate(:mcp)

      assert conn.status == 401
      assert Formata.JSON.decode!(conn.resp_body) == %{"error" => "Unauthorized"}
      refute conn.assigns[:resource_auth]
    end
  end

  test "an enabled OAuth client activates an exact canonical metadata challenge" do
    oauth_client_fixture!(resources: [:mcp], scopes: ["github::*"])

    conn = conn(:post, "/mcp") |> authenticate(:mcp)

    assert conn.status == 401
    assert Formata.JSON.decode!(conn.resp_body)["error"] == "invalid_token"

    assert get_resp_header(conn, "www-authenticate") == [
             ~s(Bearer resource_metadata="#{Resources.metadata_uri(:mcp)}")
           ]
  end

  test "query-bearing and noncanonical requests omit resource metadata" do
    oauth_client_fixture!(resources: [:mcp], scopes: ["github::*"])

    for path <- ["/mcp?x=1", "/nested/mcp"] do
      conn = conn(:post, path) |> authenticate(:mcp)

      assert conn.status == 401
      assert [challenge] = get_resp_header(conn, "www-authenticate")
      refute challenge =~ "resource_metadata"
    end
  end

  test "PAT-only protection preserves the existing unauthorized response" do
    pat_fixture!()

    conn = conn(:post, "/mcp") |> authenticate(:mcp)

    assert conn.status == 401
    assert Formata.JSON.decode!(conn.resp_body) == %{"error" => "Unauthorized"}
    assert get_resp_header(conn, "www-authenticate") == []
  end

  test "an inactive-only PAT row activates protection but never authenticates" do
    {_client, token} = pat_fixture!(active: false)

    missing = conn(:post, "/mcp") |> authenticate(:mcp)
    invalid = conn(:post, "/mcp") |> bearer(token) |> authenticate(:mcp)

    for conn <- [missing, invalid] do
      assert conn.status == 401
      assert Formata.JSON.decode!(conn.resp_body) == %{"error" => "Unauthorized"}
      refute conn.assigns[:resource_auth]
    end
  end

  test "shared token lists cannot authorize a protected resource" do
    pat_fixture!()
    Application.put_env(:backplane, :auth_token, "single-token")

    Application.put_env(:backplane, :auth_tokens, [
      "bp2_" <> Base.url_encode64(:binary.copy(<<1>>, 32), padding: false),
      "old-token"
    ])

    for token <- [
          "single-token",
          "old-token",
          "bp2_" <> Base.url_encode64(:binary.copy(<<1>>, 32), padding: false)
        ] do
      rejected = conn(:post, "/mcp") |> bearer(token) |> authenticate(:mcp)
      assert rejected.status == 401
      refute rejected.assigns[:resource_auth]
    end
  end

  test "a client without an issued credential still protects the resource" do
    assert {:ok, _client} = Clients.create_client(%{name: "unissued", scopes: ["*"]})
    rejected = conn(:post, "/mcp") |> authenticate(:mcp)
    assert rejected.status == 401
    refute rejected.assigns[:resource_auth]
  end

  test "required_scope decorates OAuth challenges but does not authorize" do
    oauth_client_fixture!(resources: [:v1], scopes: ["llm::invoke"])

    opts =
      ResourceAuthPlug.init(
        resource: :v1,
        required_scope: {__MODULE__, :required_scope, ["models"]}
      )

    missing = ResourceAuthPlug.call(conn(:get, "/v1/models"), opts)

    assert get_resp_header(missing, "www-authenticate") == [
             ~s(Bearer scope="llm::models")
           ]

    token = oauth_token!(:v1, ["llm::invoke"])

    authenticated =
      conn(:get, "/v1/models")
      |> bearer(token.value)
      |> ResourceAuthPlug.call(opts)

    assert authenticated.status == nil
    assert authenticated.assigns.resource_auth.scopes == ["llm::invoke"]
  end

  test "invalid opaque credentials use OAuth errors when OAuth is enabled" do
    oauth_client_fixture!(resources: [:v1], scopes: ["llm::models"])

    conn =
      :get
      |> conn("/v1")
      |> bearer("opaque-invalid")
      |> authenticate(:v1)

    assert conn.status == 401
    assert Formata.JSON.decode!(conn.resp_body)["error"] == "invalid_token"

    assert [challenge] = get_resp_header(conn, "www-authenticate")
    assert challenge =~ ~s(error="invalid_token")
    assert challenge =~ ~s(resource_metadata="#{Resources.metadata_uri(:v1)}")
  end

  test "serializes challenge fields in stable order and escapes quoted values" do
    oauth_client_fixture!(resources: [:mcp], scopes: ["github::*"])

    conn =
      conn(:post, "/mcp")
      |> BearerChallenge.put(:mcp, error: ~s(bad"\\value), scope: ~s(tool"\\scope))

    assert get_resp_header(conn, "www-authenticate") == [
             ~s(Bearer error="bad\\"\\\\value", scope="tool\\"\\\\scope", resource_metadata="#{Resources.metadata_uri(:mcp)}")
           ]
  end

  test "never derives metadata links from request host headers" do
    oauth_client_fixture!(resources: [:mcp], scopes: ["github::*"])

    conn =
      %{conn(:post, "/mcp") | host: "attacker.example"}
      |> authenticate(:mcp)

    assert [challenge] = get_resp_header(conn, "www-authenticate")
    assert challenge =~ Resources.metadata_uri(:mcp)
    refute challenge =~ "attacker.example"
  end

  describe "endpoint mode" do
    test "missing credentials are challenged even when no clients exist" do
      endpoint = endpoint!("e", mcp_prefixes: ["day"])

      conn = conn(:post, "/endpoints/e/mcp") |> on_endpoint(endpoint) |> authenticate(:mcp)

      assert conn.status == 401
      assert conn.halted
      assert Formata.JSON.decode!(conn.resp_body)["error"] == "invalid_token"

      assert get_resp_header(conn, "www-authenticate") == [
               ~s(Bearer resource_metadata="#{Resources.metadata_uri({:endpoint, "e", :mcp})}")
             ]

      refute conn.assigns[:resource_auth]
    end

    test "invalid and malformed credentials are challenged" do
      endpoint = endpoint!("e", mcp_prefixes: ["day"])

      for conn <- [
            conn(:post, "/endpoints/e/mcp") |> bearer("unknown"),
            conn(:post, "/endpoints/e/mcp") |> put_req_header("authorization", "Basic abc")
          ] do
        conn = conn |> on_endpoint(endpoint) |> authenticate(:mcp)

        assert conn.status == 401
        assert [challenge] = get_resp_header(conn, "www-authenticate")
        assert challenge =~ ~s(error="invalid_token")
        assert challenge =~ Resources.metadata_uri({:endpoint, "e", :mcp})
        refute conn.assigns[:resource_auth]
      end
    end

    test "client tokens get scopes narrowed to the endpoint prefixes" do
      endpoint = endpoint!("e", mcp_prefixes: ["day"])
      {client, token} = pat_fixture!(scopes: ["*"])

      conn =
        conn(:post, "/endpoints/e/mcp")
        |> bearer(token)
        |> on_endpoint(endpoint)
        |> authenticate(:mcp)

      assert conn.status == nil
      assert conn.assigns.client.id == client.id
      assert conn.assigns.tool_scopes == ["day::*"]

      assert conn.assigns.resource_auth == %{
               kind: :client_token,
               subject: nil,
               client_id: client.id,
               principal_metadata: %{},
               resource: {:endpoint, "e", :mcp},
               scopes: ["day::*"]
             }
    end

    test "v1 endpoint keeps caller scopes and assigns no tool scopes" do
      endpoint = endpoint!("e", mcp_enabled: false, llm_enabled: true, models: ["m"])
      {_client, token} = pat_fixture!(scopes: ["llm::invoke"])

      conn =
        conn(:post, "/endpoints/e/v1/responses")
        |> bearer(token)
        |> on_endpoint(endpoint)
        |> authenticate(:v1)

      assert conn.status == nil
      assert conn.assigns.resource_auth.resource == {:endpoint, "e", :v1}
      assert conn.assigns.resource_auth.scopes == ["llm::invoke"]
      refute Map.has_key?(conn.assigns, :tool_scopes)
    end

    test "restricted endpoints forbid unlisted client tokens and admit listed ones" do
      {listed, listed_token} = pat_fixture!(scopes: ["*"])
      {_other, other_token} = pat_fixture!(scopes: ["*"])

      endpoint =
        endpoint!("e", mcp_prefixes: ["day"], restrict_clients: true, client_ids: [listed.id])

      forbidden =
        conn(:post, "/endpoints/e/mcp")
        |> bearer(other_token)
        |> on_endpoint(endpoint)
        |> authenticate(:mcp)

      assert forbidden.status == 403
      assert forbidden.halted
      assert Formata.JSON.decode!(forbidden.resp_body) == %{"error" => "Forbidden"}
      refute forbidden.assigns[:resource_auth]
      refute Map.has_key?(forbidden.assigns, :client)

      allowed =
        conn(:post, "/endpoints/e/mcp")
        |> bearer(listed_token)
        |> on_endpoint(endpoint)
        |> authenticate(:mcp)

      assert allowed.status == nil
      assert allowed.assigns.resource_auth.client_id == listed.id
    end

    test "OAuth tokens authenticate only on their exact endpoint binding" do
      e = endpoint!("e", mcp_prefixes: ["day"])
      f = endpoint!("f", mcp_prefixes: ["day"])

      root_token = oauth_token!(:mcp, ["day::now"])
      endpoint_token = oauth_token!({:endpoint, "e", :mcp}, ["day::now", "github::read"], [:mcp])

      accepted =
        conn(:post, "/endpoints/e/mcp")
        |> bearer(endpoint_token.value)
        |> on_endpoint(e)
        |> authenticate(:mcp)

      assert accepted.status == nil
      refute Map.has_key?(accepted.assigns, :client)

      assert accepted.assigns.resource_auth == %{
               kind: :oauth,
               access_token_id: endpoint_token.id,
               subject: endpoint_token.sub,
               client_id: endpoint_token.client_id,
               principal_metadata: %{},
               resource: {:endpoint, "e", :mcp},
               scopes: ["day::now"]
             }

      assert accepted.assigns.tool_scopes == ["day::now"]

      root_on_endpoint =
        conn(:post, "/endpoints/e/mcp")
        |> bearer(root_token.value)
        |> on_endpoint(e)
        |> authenticate(:mcp)

      endpoint_on_root = conn(:post, "/mcp") |> bearer(endpoint_token.value) |> authenticate(:mcp)

      endpoint_on_other =
        conn(:post, "/endpoints/f/mcp")
        |> bearer(endpoint_token.value)
        |> on_endpoint(f)
        |> authenticate(:mcp)

      for conn <- [root_on_endpoint, endpoint_on_root, endpoint_on_other] do
        assert conn.status == 401
        assert Formata.JSON.decode!(conn.resp_body)["error"] == "invalid_token"
        refute conn.assigns[:resource_auth]
      end
    end

    test "endpoint OAuth access follows enablement and the client restriction list" do
      e = endpoint!("e", mcp_prefixes: ["day"])
      token = oauth_token!({:endpoint, "e", :mcp}, ["day::*"], [:mcp])

      call = fn endpoint ->
        conn(:post, "/endpoints/e/mcp")
        |> bearer(token.value)
        |> on_endpoint(endpoint)
        |> authenticate(:mcp)
      end

      assert call.(e).status == nil

      assert {:ok, disabled} = Backplane.Endpoints.set_enabled(e, false)
      assert call.(disabled).status == 404
      assert call.(e).status == 404

      assert {:ok, enabled} = Backplane.Endpoints.set_enabled(disabled, true)
      assert call.(enabled).status == nil

      assert {:ok, listed} =
               Backplane.Endpoints.update(enabled, %{
                 restrict_clients: true,
                 oauth_client_ids: [token.client_id]
               })

      assert call.(listed).status == nil

      assert {:ok, removed} = Backplane.Endpoints.update(listed, %{oauth_client_ids: []})
      rejected = call.(removed)
      assert rejected.status == 401
      assert Formata.JSON.decode!(rejected.resp_body)["error"] == "invalid_token"
    end

    test "rejects an endpoint whose feature does not match the plug resource" do
      mcp_only = endpoint!("e", mcp_prefixes: ["day"])
      {_client, token} = pat_fixture!(scopes: ["*"])

      conn =
        conn(:post, "/endpoints/e/v1/responses")
        |> bearer(token)
        |> on_endpoint(mcp_only)
        |> authenticate(:v1)

      assert conn.status == 404
      assert conn.halted
      refute conn.assigns[:resource_auth]

      skill =
        conn(:get, "/endpoints/e/skill")
        |> bearer(token)
        |> on_endpoint(mcp_only)
        |> authenticate(:skill_protocol)

      assert skill.status == 404
      refute skill.assigns[:resource_auth]
    end
  end

  def required_scope(_conn, suffix), do: "llm::" <> suffix

  defp authenticate(conn, resource) do
    ResourceAuthPlug.call(conn, ResourceAuthPlug.init(resource: resource))
  end

  defp bearer(conn, token), do: put_req_header(conn, "authorization", "Bearer #{token}")

  defp oauth_token!(resource, scopes, client_resources \\ nil) do
    user = auth_user_fixture!()
    client = oauth_client_fixture!(resources: client_resources || [resource], scopes: scopes)
    resource_access_token_fixture!(user, client, scopes, resource)
  end

  defp endpoint!(name, attrs) do
    {:ok, endpoint} =
      attrs
      |> Map.new()
      |> Map.put_new(:mcp_enabled, true)
      |> Map.put(:name, name)
      |> Backplane.Endpoints.create()

    endpoint
  end

  defp on_endpoint(conn, endpoint), do: put_private(conn, :backplane_endpoint, endpoint)

  defp pat_fixture!(attrs \\ []) do
    {:ok, client, token} =
      Clients.issue_client(%{
        name: "PAT #{System.unique_integer([:positive])}",
        scopes: Keyword.get(attrs, :scopes, ["*"]),
        active: Keyword.get(attrs, :active, true),
        metadata: Keyword.get(attrs, :metadata, %{})
      })

    {client, token}
  end

  defp restore_env(key, nil), do: Application.delete_env(:backplane, key)
  defp restore_env(key, value), do: Application.put_env(:backplane, key, value)
end
