defmodule Backplane.Api.SessionTitlesTest do
  use Backplane.Api.ConnCase, async: false

  alias Backplane.{Auth, Clients, Endpoints, Repo, Settings}

  alias Backplane.LLM.{
    ModelAlias,
    ModelResolver,
    Provider,
    ProviderApi,
    ProviderModel,
    ProviderModelSurface
  }

  alias Backplane.LLM.Titles.Config
  alias Backplane.Settings.Credentials

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, owner) do
      {:ok, json, conn} = read_body(conn)
      send(owner, {:title_request, conn.request_path, Formata.JSON.decode!(json)})

      body = %{
        id: "resp_fixture",
        status: "completed",
        object: "response",
        model: "gpt-6-luna",
        output: [
          %{
            type: "message",
            role: "assistant",
            content: [%{type: "output_text", text: "Repair session export"}]
          }
        ],
        usage: %{input_tokens: 16, output_tokens: 3, total_tokens: 19}
      }

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Formata.JSON.encode!(body))
    end
  end

  setup do
    previous = Settings.get("llm.titles.config")
    aliases = Settings.get(ModelAlias.setting_key())
    :ok = Settings.set("llm.titles.config", nil)
    {:ok, server} = Gaoxy.HTTP.start_link(plug: {Upstream, self()}, port: 0)
    %{local: {:ok, {_, port}}} = Gaoxy.info(server, :http)
    {:ok, _} = Credentials.store("title-fixture-key", "fixture-key", "llm")
    {:ok, p} = Provider.create(%{name: "title-server", credential: "title-fixture-key"})

    {:ok, api} =
      ProviderApi.create(%{
        provider_id: p.id,
        api_surface: :openai,
        native_protocols: [:openai_responses],
        base_url: "http://127.0.0.1:#{port}/gateway/v1"
      })

    {:ok, m} = ProviderModel.create(%{provider_id: p.id, model: "gpt-6-luna"})
    {:ok, _} = ProviderModelSurface.create(%{provider_model_id: m.id, provider_api_id: api.id})
    {:ok, _} = ModelAlias.create(%{alias: "gpt-6-luna", target: "title-server/gpt-6-luna"})
    ModelResolver.clear_cache()

    on_exit(fn ->
      Settings.set("llm.titles.config", previous)
      Settings.set(ModelAlias.setting_key(), aliases)
      ModelResolver.clear_cache()
      if Process.alive?(server), do: Gaoxy.stop(server)
    end)

    %{api: api}
  end

  test "the first policy uses gpt-6-luna, main and named paths return the same contract" do
    {:ok, config} = Config.save(nil, %{})
    {client, token} = issue(["llm::invoke"])

    {:ok, ep} =
      Endpoints.create(%{
        name: "titles",
        llm_enabled: true,
        models: ["gpt-6-luna"],
        restrict_clients: true,
        client_ids: [client.id]
      })

    for path <- ["/api/llm/titles", "/endpoints/titles/api/llm/titles"] do
      id = Ecto.UUID.generate()
      conn = invoke(path, token, json(id))

      assert %{
               "title" => "Repair session export",
               "generation_id" => ^id,
               "request_id" => request_id,
               "policy_version" => version
             } = json_response(conn, 200)

      assert version == config.policy_version
      assert get_resp_header(conn, "x-request-id") == [request_id]
      assert_receive {:title_request, "/gateway/v1/responses", %{"model" => "gpt-6-luna"}}
    end

    {:ok, _} = Endpoints.update(ep, %{models: ["title-server/gpt-6-luna"]})

    assert %{"error" => %{"code" => "model_forbidden"}} =
             invoke("/endpoints/titles/api/llm/titles", token, json()) |> json_response(403)

    refute_received {:title_request, _, _}
  end

  test "opaque request IDs fit the title contract even when Plug accepts a longer header" do
    {_client, token} = issue(["llm::invoke"])

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-request-id", String.duplicate("a", 160))
      |> post("/api/llm/titles", "{")

    assert %{"request_id" => id, "error" => %{"code" => "invalid_json"}} =
             json_response(conn, 400)

    assert byte_size(id) in 1..128
    assert get_resp_header(conn, "x-request-id") == [id]
  end

  test "authorization precedes body reads on both paths" do
    {:ok, _} = Config.save(nil, %{})
    {listed, models_token} = issue(["llm::models"])
    {_other, unlisted} = issue(["llm::invoke"])

    {:ok, _} =
      Endpoints.create(%{
        name: "restricted",
        llm_enabled: true,
        models: ["gpt-6-luna"],
        restrict_clients: true,
        client_ids: [listed.id]
      })

    huge = :binary.copy("?", 33 * 1024)

    for path <- ["/api/llm/titles", "/endpoints/restricted/api/llm/titles"] do
      assert invoke(path, models_token, huge).status == 403
    end

    assert invoke("/endpoints/restricted/api/llm/titles", unlisted, huge).status == 403
    assert invoke("/endpoints/restricted/api/llm/titles", nil, huge).status == 401
    assert invoke("/endpoints/missing/api/llm/titles", unlisted, huge).status == 404
    refute_received {:title_request, _, _}
  end

  test "OAuth credentials are bound to their exact v1 audience" do
    {:ok, _} = Config.save(nil, %{})

    for name <- ["first", "second"],
        do: {:ok, _} = Endpoints.create(%{name: name, llm_enabled: true, models: ["gpt-6-luna"]})

    user_id = System.unique_integer([:positive])

    {:ok, user} =
      Auth.Accounts.create_user(%{email: "titles-#{user_id}@example.test", name: "Titles"})

    {:ok, %{client: client}} =
      Auth.OAuth.create_client(%{
        name: "Titles #{user_id}",
        redirect_uris: ["https://client.example.test/callback"],
        scopes: ["llm::invoke"],
        resources: [:v1],
        confidential: true,
        pkce: true
      })

    token = oauth_token(user, client, {:endpoint, "first", :v1})
    assert invoke("/endpoints/first/api/llm/titles", token, json()).status == 200
    assert_receive {:title_request, _, _}

    for path <- ["/endpoints/second/api/llm/titles", "/api/llm/titles"] do
      assert invoke(path, token, "{broken").status == 401
    end

    assert invoke("/endpoints/first/api/llm/titles", oauth_token(user, client, :v1), "{broken").status ==
             401

    refute_received {:title_request, _, _}
  end

  test "bounded parser, stable failures, unavailable and disabled targets skip the provider", %{
    api: api
  } do
    {_client, token} = issue(["llm::invoke"])
    path = "/api/llm/titles"

    assert %{"error" => %{"code" => "unconfigured"}} =
             invoke(path, token, json()) |> json_response(503)

    {:ok, config} = Config.save(nil, %{})
    assert invoke(path, token, :binary.copy("x", 32 * 1024 + 1)).status == 413
    assert invoke(path, token, json(), "text/plain").status == 415
    assert invoke(path, token, "{").status == 400
    assert invoke(path, token, ~s({"model":"other"})).status == 400
    {:ok, off} = Config.set_enabled(config, false)

    assert %{"error" => %{"code" => "disabled"}} =
             invoke(path, token, json()) |> json_response(503)

    {:ok, _} = Config.set_enabled(off, true)
    {:ok, _} = ProviderApi.update(api, %{enabled: false})

    assert %{"error" => %{"code" => "target_unavailable"}} =
             invoke(path, token, json()) |> json_response(503)

    {:ok, _} = Endpoints.create(%{name: "offline", enabled: false, llm_enabled: true})
    {:ok, _} = Endpoints.create(%{name: "mcp-only", mcp_enabled: true})

    for ep <- ["offline", "mcp-only"],
        do: assert(invoke("/endpoints/#{ep}/api/llm/titles", token, json()).status == 404)

    refute_received {:title_request, _, _}
  end

  defp invoke(path, token, body, content_type \\ "application/json") do
    conn = build_conn() |> put_req_header("content-type", content_type)
    conn = if token, do: put_req_header(conn, "authorization", "Bearer #{token}"), else: conn
    post(conn, path, body)
  end

  defp json(id \\ Ecto.UUID.generate()),
    do: Formata.JSON.encode!(%{input: "Repair session export after restart", generation_id: id})

  defp issue(scopes) do
    {:ok, client, value} =
      Clients.issue_client(%{
        name: "titles-#{System.unique_integer([:positive])}",
        scopes: scopes
      })

    {client, value}
  end

  defp oauth_token(user, client, resource) do
    code =
      Repo.insert!(%Backplane.Oauth.Ecto.Token{
        type: "code",
        value: Ecto.UUID.generate(),
        client_id: client.id,
        sub: user.id,
        scope: "llm::invoke",
        expires_at: System.system_time(:second) + 60
      })

    {:ok, _} = Auth.TokenResources.bind_issued("code", client.id, code.value, resource)

    oauth_client =
      client.id |> Auth.OAuth.get_client() |> Backplane.Oauth.Ecto.OauthMapper.to_oauth_schema()

    {:ok, token} =
      Backplane.Oauth.Ecto.AccessTokens.create(
        %{client: oauth_client, sub: user.id, scope: "llm::invoke", previous_code: code.value},
        refresh_token: true
      )

    {:ok, _} = Auth.TokenResources.bind_issued("access_token", client.id, token.value, resource)
    grant = Auth.Grants.allow!(user, client, resource, "llm::invoke")
    {:ok, _} = Auth.Grants.snapshot(token.id, grant, user)
    token.value
  end
end
