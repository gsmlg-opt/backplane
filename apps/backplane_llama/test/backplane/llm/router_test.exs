defmodule Backplane.LLM.RouterTest do
  use BackplaneLlama.DataCase, async: false

  import Plug.Conn
  import Plug.Test
  import Backplane.Auth.Fixtures

  alias Backplane.Auth.Resources
  alias Backplane.Embedding

  alias Backplane.LLM.{
    ModelAlias,
    ModelResolver,
    Provider,
    ProviderApi,
    ProviderModel,
    ProviderModelSurface,
    RateLimiter,
    Router
  }

  alias Backplane.Settings.Credentials

  defmodule MoonshotUpstream do
    use Plug.Router

    plug(Plug.Parsers, parsers: [:json], json_decoder: Formata.JSON)
    plug(:match)
    plug(:dispatch)

    post "/v1/chat/completions" do
      moonshot_response(conn)
    end

    post "/anthropic/v1/messages" do
      moonshot_response(conn)
    end

    defp moonshot_response(conn) do
      if store = Application.get_env(:backplane, :router_test_moonshot_store) do
        Agent.update(store, &Map.put(&1, :body, conn.body_params))
      end

      if get_in(conn.body_params, ["thinking", "type"]) == "disabled" do
        send_resp(
          conn,
          400,
          Formata.JSON.encode!(%{
            "error" => %{
              "type" => "invalid_request_error",
              "message" => "invalid thinking: only type=enabled is allowed for this model"
            }
          })
        )
      else
        send_resp(
          conn,
          200,
          Formata.JSON.encode!(%{
            "id" => "chatcmpl-moonshot-test",
            "object" => "chat.completion",
            "model" => conn.body_params["model"],
            "choices" => [
              %{
                "index" => 0,
                "message" => %{"role" => "assistant", "content" => "ok"},
                "finish_reason" => "stop"
              }
            ],
            "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
          })
        )
      end
    end

    match _ do
      send_resp(conn, 404, "Not Found")
    end
  end

  defmodule CodexUpstream do
    use Plug.Router

    plug(Plug.Parsers, parsers: [:json], json_decoder: Formata.JSON)
    plug(:match)
    plug(:dispatch)

    post "/backend-api/codex/responses" do
      if store = Application.get_env(:backplane, :router_test_codex_store) do
        Agent.update(store, fn _ ->
          %{
            path: conn.request_path,
            headers: conn.req_headers,
            body: conn.body_params
          }
        end)
      end

      events = [
        %{"type" => "response.output_text.delta", "delta" => "Hello"},
        %{"type" => "response.output_text.delta", "delta" => " from Codex"},
        %{
          "type" => "response.completed",
          "response" => %{
            "usage" => %{"input_tokens" => 3, "output_tokens" => 4, "total_tokens" => 7}
          }
        }
      ]

      send_sse(conn, events)
    end

    match _ do
      send_resp(conn, 404, "Not Found")
    end

    defp send_sse(conn, events) do
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_chunked(200)

      Enum.reduce(events, conn, fn event, conn ->
        {:ok, conn} = Plug.Conn.chunk(conn, "data: #{Formata.JSON.encode!(event)}\n\n")
        conn
      end)
    end
  end

  setup do
    auth_token = Application.get_env(:backplane, :auth_token)
    auth_tokens = Application.get_env(:backplane, :auth_tokens)

    Application.delete_env(:backplane, :auth_token)
    Application.delete_env(:backplane, :auth_tokens)

    on_exit(fn ->
      restore_env(:auth_token, auth_token)
      restore_env(:auth_tokens, auth_tokens)
    end)

    Credentials.store("router-anthropic-cred", "sk-ant-test-key-abcd", "llm")
    Credentials.store("router-openai-cred", "sk-openai-test-key", "llm")
    Credentials.store("router-anthropic-rl-cred", "sk-ant-test-rl-abcd", "llm")
    Credentials.store("router-openai-rl-cred", "sk-openai-test-rl-abcd", "llm")
    Credentials.store("router-embedding-cred", "sk-embedding-test-key", "llm")
    ModelResolver.clear_cache()
    RateLimiter.reset()
    :ok = Backplane.Settings.set(ModelAlias.setting_key(), %{})
    :ok = Backplane.Settings.set(ModelAlias.provider_setting_key(), [])
    :ok
  end

  defp llm_request(method, path, body \\ nil) do
    conn_body = if body, do: Formata.JSON.encode!(body), else: ""
    conn = conn(method, path, conn_body)
    conn = put_req_header(conn, "content-type", "application/json")
    Router.call(conn, Router.init([]))
  end

  defp public_llm_request(method, path, body) do
    conn_body = if body, do: Formata.JSON.encode!(body), else: ""

    conn(method, path, conn_body)
    |> put_req_header("content-type", "application/json")
    |> Backplane.LLM.ProxyPlug.call(Backplane.LLM.ProxyPlug.init([]))
  end

  defp public_llm_request(method, path) do
    conn(method, path)
    |> Backplane.LLM.ProxyPlug.call(Backplane.LLM.ProxyPlug.init([]))
  end

  defp public_authenticated_llm_request(method, path, token, body \\ nil) do
    conn_body = if body, do: Formata.JSON.encode!(body), else: ""

    method
    |> conn(path, conn_body)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer #{token}")
    |> Backplane.LLM.ProxyPlug.call(Backplane.LLM.ProxyPlug.init([]))
  end

  defp json_body(conn), do: Formata.JSON.decode!(conn.resp_body)

  defp restore_env(key, nil), do: Application.delete_env(:backplane, key)
  defp restore_env(key, value), do: Application.put_env(:backplane, key, value)

  describe "Responses WebSocket admission" do
    test "rejects a GET without WebSocket upgrade headers" do
      conn = conn(:get, "/v1/responses") |> Backplane.LLM.ProxyPlug.call([])
      assert conn.status == 400
      assert conn.state == :sent
      assert get_resp_header(conn, "upgrade") == []
      assert Formata.JSON.decode!(conn.resp_body)["error"]["code"] == "invalid_upgrade"
    end

    test "authenticates and requires invoke scope before reporting transport availability" do
      models = resource_token!(:v1, ["llm::models"], [:v1])
      invoke = resource_token!(:v1, ["llm::invoke"], [:v1])

      assert public_llm_request(:get, "/v1/responses").status == 401
      assert public_authenticated_llm_request(:get, "/v1/responses", "invalid").status == 401
      assert public_authenticated_llm_request(:get, "/v1/responses", models.value).status == 403
      assert public_authenticated_llm_request(:get, "/v1/responses", invoke.value).status == 400
    end
  end

  describe "protected /v1 resource" do
    test "returns the canonical resource descriptor in open mode" do
      conn = public_llm_request(:get, "/v1")

      assert conn.status == 200

      assert json_body(conn) == %{
               "resource" => Resources.uri(:v1),
               "resource_documentation" => Resources.documentation_uri(:v1)
             }
    end

    test "returns the canonical resource descriptor to an authenticated client" do
      token = resource_token!(:v1, ["llm::models"], [:v1])

      conn = public_authenticated_llm_request(:get, "/v1", token.value)

      assert conn.status == 200
      assert json_body(conn)["resource"] == Resources.uri(:v1)
    end

    test "challenges the protected canonical descriptor with resource metadata" do
      oauth_client_fixture!(resources: [:v1], scopes: ["llm::models"])

      conn = public_llm_request(:get, "/v1")

      assert conn.status == 401
      assert Formata.JSON.decode!(conn.resp_body) == %{"error" => "invalid_token"}

      assert get_resp_header(conn, "www-authenticate") == [
               ~s(Bearer resource_metadata="#{Resources.metadata_uri(:v1)}")
             ]
    end

    test "query-bearing and trailing-slash descriptor challenges omit resource metadata" do
      oauth_client_fixture!(resources: [:v1], scopes: ["llm::models"])

      for path <- ["/v1?x=1", "/v1/"] do
        conn = public_llm_request(:get, path)

        assert conn.status == 401
        assert get_resp_header(conn, "www-authenticate") == ["Bearer"]
      end
    end

    test "nested missing and invalid token challenges include the least scope" do
      oauth_client_fixture!(resources: [:v1], scopes: ["llm::models", "llm::invoke"])

      for {method, path, scope} <- [
            {:get, "/v1/models", "llm::models"},
            {:get, "/v1/codex/models", "llm::models"},
            {:get, "/v1/model-catalog/codex", "llm::models"},
            {:get, "/v1/model-catalog/sigma", "llm::models"},
            {:get, "/v1/model-catalog/synapsis", "llm::models"},
            {:post, "/v1/responses", "llm::invoke"}
          ] do
        missing = public_llm_request(method, path)
        invalid = public_authenticated_llm_request(method, path, "invalid-token")

        assert missing.status == 401
        assert get_resp_header(missing, "www-authenticate") == [~s(Bearer scope="#{scope}")]

        assert invalid.status == 401

        assert get_resp_header(invalid, "www-authenticate") == [
                 ~s(Bearer error="invalid_token", scope="#{scope}")
               ]
      end
    end

    test "keeps model discovery and invocation grants separate" do
      models = resource_token!(:v1, ["llm::models"], [:v1])
      invoke = resource_token!(:v1, ["llm::invoke"], [:v1])

      assert public_authenticated_llm_request(:get, "/v1/models", models.value).status == 200

      denied_invoke =
        public_authenticated_llm_request(
          :post,
          "/v1/responses",
          models.value,
          %{"model" => "unknown/model", "input" => "hi"}
        )

      assert denied_invoke.status == 403
      assert Formata.JSON.decode!(denied_invoke.resp_body) == %{"error" => "insufficient_scope"}

      allowed_invoke =
        public_authenticated_llm_request(
          :post,
          "/v1/responses",
          invoke.value,
          %{"model" => "unknown/model", "input" => "hi"}
        )

      assert allowed_invoke.status == 404

      denied_models =
        public_authenticated_llm_request(:get, "/v1/models", invoke.value)

      assert denied_models.status == 403
      assert Formata.JSON.decode!(denied_models.resp_body) == %{"error" => "insufficient_scope"}
    end

    test "accepts both v1 and global wildcard grants" do
      for scopes <- [["llm::*"], ["*"]] do
        token = resource_token!(:v1, scopes, [:v1])

        assert public_authenticated_llm_request(:get, "/v1/models", token.value).status == 200

        conn =
          public_authenticated_llm_request(
            :post,
            "/v1/responses",
            token.value,
            %{"model" => "unknown/model", "input" => "hi"}
          )

        assert conn.status == 404
      end
    end

    test "PAT scopes apply, retired shared tokens fail, and open mode retains LLM access" do
      {_client, unrelated_pat} = pat_fixture!(scopes: ["unrelated::scope"])

      denied_models = public_authenticated_llm_request(:get, "/v1/models", unrelated_pat)
      assert denied_models.status == 403
      assert json_body(denied_models) == %{"error" => "insufficient_scope"}

      denied_invoke =
        public_authenticated_llm_request(
          :post,
          "/v1/responses",
          unrelated_pat,
          %{"model" => "unknown/model", "input" => "hi"}
        )

      assert denied_invoke.status == 403
      assert json_body(denied_invoke) == %{"error" => "insufficient_scope"}

      {_client, pat} = pat_fixture!(scopes: ["llm::*"])

      assert public_authenticated_llm_request(:get, "/v1/models", pat).status == 200

      pat_invoke =
        public_authenticated_llm_request(
          :post,
          "/v1/responses",
          pat,
          %{"model" => "unknown/model", "input" => "hi"}
        )

      assert pat_invoke.status == 404

      Application.put_env(:backplane, :auth_token, "legacy-secret")

      assert public_authenticated_llm_request(:get, "/v1/models", "legacy-secret").status == 401

      legacy_invoke =
        public_authenticated_llm_request(
          :post,
          "/v1/responses",
          "legacy-secret",
          %{"model" => "unknown/model", "input" => "hi"}
        )

      assert legacy_invoke.status == 401

      Application.delete_env(:backplane, :auth_token)
      Backplane.Repo.delete_all(Backplane.Clients.Client)
      Backplane.Clients.refresh_cache()

      assert public_llm_request(:get, "/v1/models").status == 200

      open_invoke =
        public_llm_request(
          :post,
          "/v1/responses",
          %{"model" => "unknown/model", "input" => "hi"}
        )

      assert open_invoke.status == 404
    end

    test "rejects an MCP-audience token without opaque fallback" do
      token = resource_token!(:mcp, ["llm::models"], [:mcp, :v1])
      Application.put_env(:backplane, :auth_token, token.value)

      conn = public_authenticated_llm_request(:get, "/v1/models", token.value)

      assert conn.status == 401
      assert Formata.JSON.decode!(conn.resp_body) == %{"error" => "invalid_token"}

      assert get_resp_header(conn, "www-authenticate") == [
               ~s(Bearer error="invalid_token", scope="llm::models")
             ]
    end
  end

  describe "public GET /v1/models via ProxyPlug" do
    test "returns exposed models on the root model list" do
      create_provider_model(
        "anthropic-prod",
        :anthropic,
        "claude-sonnet",
        "router-anthropic-cred"
      )

      create_provider_model("openai-prod", :openai, "gpt-4o", "router-openai-cred")

      conn = public_llm_request(:get, "/v1/models")

      assert conn.status == 200
      body = json_body(conn)
      ids = Enum.map(body["data"], & &1["id"])

      assert Map.keys(body) |> Enum.sort() == ["data", "object"]
      assert body["object"] == "list"
      assert "anthropic-prod/claude-sonnet" in ids
      assert "openai-prod/gpt-4o" in ids
    end

    test "returns the OpenAI list envelope when no models are exposed" do
      conn = public_llm_request(:get, "/v1/models")

      assert conn.status == 200
      body = json_body(conn)

      assert Map.keys(body) |> Enum.sort() == ["data", "object"]
      assert body == %{"object" => "list", "data" => []}
    end
  end

  describe "public GET /v1/codex/models via ProxyPlug" do
    test "returns the explicit catalog envelope" do
      conn = public_llm_request(:get, "/v1/codex/models")

      assert conn.status == 200
      assert json_body(conn) == %{"models" => []}
    end
  end

  describe "public client model catalogs" do
    test "only the three catalogs are available, with model discovery grants" do
      models = resource_token!(:v1, ["llm::models"], [:v1])
      invoke = resource_token!(:v1, ["llm::invoke"], [:v1])

      for client <- ~w(codex sigma synapsis) do
        path = "/v1/model-catalog/" <> client
        assert public_authenticated_llm_request(:get, path, models.value).status == 200
        assert public_authenticated_llm_request(:get, path, invoke.value).status == 403
      end

      for path <- [
            "/v1/model-catalog",
            "/v1/model-catalog/unknown",
            "/v1/model-catalog/sigma/models"
          ] do
        assert public_authenticated_llm_request(:get, path, models.value).status == 404
      end

      assert public_authenticated_llm_request(:post, "/v1/model-catalog/sigma", invoke.value).status ==
               404
    end
  end

  describe "public POST /v1/messages via ProxyPlug" do
    test "routes public Anthropic messages requests to the Anthropic surface" do
      conn =
        public_llm_request(:post, "/v1/messages", %{
          "model" => "unknown-provider/unknown-model",
          "messages" => [%{"role" => "user", "content" => "hi"}],
          "max_tokens" => 100
        })

      assert conn.status == 404
      body = json_body(conn)
      assert body["type"] == "error"
      assert body["error"]["type"] == "not_found_error"
    end
  end

  describe "public POST /v1/responses via ProxyPlug" do
    test "routes public Responses API requests to the OpenAI surface" do
      conn =
        public_llm_request(:post, "/v1/responses", %{
          "model" => "unknown-provider/unknown-model",
          "input" => "hi"
        })

      assert conn.status == 404
      body = json_body(conn)
      assert is_map(body["error"])
      assert body["error"]["type"] == "invalid_request_error"
      assert body["error"]["code"] == "model_not_found"
    end
  end

  describe "public POST /v1/embeddings via ProxyPlug" do
    test "routes root embedding requests through the embedding provider resolver" do
      conn =
        public_llm_request(:post, "/v1/embeddings", %{
          "model" => "unknown-provider/text-embedding-3-small",
          "input" => ["hello"]
        })

      assert conn.halted
      assert conn.status == 404
      body = json_body(conn)
      assert is_map(body["error"])
      assert body["error"]["type"] == "invalid_request_error"
      assert body["error"]["code"] == "model_not_found"
    end

    test "does not resolve regular LLM provider models as embedding models" do
      create_provider_model(
        "llm-openai-embeddings",
        :openai,
        "text-embedding-3-small",
        "router-openai-cred"
      )

      conn =
        public_llm_request(:post, "/v1/embeddings", %{
          "model" => "llm-openai-embeddings/text-embedding-3-small",
          "input" => ["hello"]
        })

      assert conn.halted
      assert conn.status == 404
      body = json_body(conn)
      assert body["error"]["code"] == "model_not_found"
    end

    test "keeps embedding provider models out of the LLM model list" do
      create_embedding_model("router-embedding-cred")

      conn = llm_request(:get, "/v1/models")
      body = json_body(conn)
      ids = Enum.map(body["data"], & &1["id"])

      refute "router-embedding/text-embedding-3-small" in ids
    end
  end

  describe "router POST /v1/messages" do
    test "returns 404 for unknown model with anthropic error shape" do
      conn =
        llm_request(:post, "/v1/messages", %{
          "model" => "unknown-provider/unknown-model",
          "messages" => [%{"role" => "user", "content" => "hi"}],
          "max_tokens" => 100
        })

      assert conn.status == 404
      body = json_body(conn)
      assert body["type"] == "error"
      assert body["error"]["type"] == "not_found_error"
      assert is_binary(body["error"]["message"])
    end

    test "returns 400 for OpenAI-only model on anthropic endpoint" do
      create_provider_model("openai-prod", :openai, "gpt-4o", "router-openai-cred")

      conn =
        llm_request(:post, "/v1/messages", %{
          "model" => "openai-prod/gpt-4o",
          "messages" => [%{"role" => "user", "content" => "hi"}],
          "max_tokens" => 100
        })

      assert conn.status == 400
      body = json_body(conn)
      assert body["error"]["type"] == "invalid_request_error"
    end

    test "returns 400 when model field is missing" do
      conn =
        llm_request(:post, "/v1/messages", %{
          "messages" => [%{"role" => "user", "content" => "hi"}],
          "max_tokens" => 100
        })

      assert conn.status == 400
      body = json_body(conn)
      assert body["type"] == "error"
      assert body["error"]["type"] == "invalid_request_error"
    end
  end

  describe "POST /v1/chat/completions" do
    test "returns 404 for unknown model with openai error shape" do
      conn =
        llm_request(:post, "/v1/chat/completions", %{
          "model" => "nonexistent-provider/gpt-99",
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      assert conn.status == 404
      body = json_body(conn)
      assert is_map(body["error"])
      assert body["error"]["type"] == "invalid_request_error"
      assert body["error"]["code"] == "model_not_found"
    end

    test "returns 400 for Anthropic-only model on OpenAI endpoint" do
      create_provider_model(
        "anthropic-prod",
        :anthropic,
        "claude-sonnet",
        "router-anthropic-cred"
      )

      conn =
        llm_request(:post, "/v1/chat/completions", %{
          "model" => "anthropic-prod/claude-sonnet",
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      assert conn.status == 400
      body = json_body(conn)
      assert is_map(body["error"])
      assert body["error"]["code"] == "api_type_mismatch"
    end

    test "preserves Moonshot OpenAI extensions and the upstream error body" do
      {:ok, store} = Agent.start_link(fn -> %{} end)
      {:ok, server_pid} = Gaoxy.HTTP.start_link(plug: {MoonshotUpstream, []}, port: 0)
      %{local: {:ok, {_ip, port}}} = Gaoxy.info(server_pid, :http)

      previous_store = Application.get_env(:backplane, :router_test_moonshot_store)
      Application.put_env(:backplane, :router_test_moonshot_store, store)

      on_exit(fn ->
        restore_env(:router_test_moonshot_store, previous_store)

        try do
          Gaoxy.stop(server_pid)
        catch
          :exit, _ -> :ok
        end

        try do
          Agent.stop(store)
        catch
          :exit, _ -> :ok
        end
      end)

      {:ok, provider} =
        Provider.create(%{
          name: "moonshot-cn-router",
          credential: "router-openai-cred",
          preset_key: "moonshot-cn"
        })

      {:ok, api} =
        ProviderApi.create(%{
          provider_id: provider.id,
          api_surface: :openai,
          base_url: "http://localhost:#{port}"
        })

      {:ok, model} =
        ProviderModel.create(%{
          provider_id: provider.id,
          model: "kimi-k2.7-code",
          source: :manual
        })

      {:ok, _surface} =
        ProviderModelSurface.create(%{
          provider_model_id: model.id,
          provider_api_id: api.id,
          enabled: true
        })

      conn =
        llm_request(:post, "/v1/chat/completions", %{
          "model" => "moonshot-cn-router/kimi-k2.7-code",
          "messages" => [%{"role" => "user", "content" => "hi"}],
          "thinking" => %{"type" => "disabled"}
        })

      assert conn.status == 400
      assert json_body(conn)["error"]["message"] =~ "invalid thinking"

      request = Agent.get(store, & &1)
      assert request.body["model"] == "kimi-k2.7-code"
      assert request.body["thinking"] == %{"type" => "disabled"}
    end

    test "preserves Moonshot Anthropic extensions and the upstream error body" do
      {:ok, store} = Agent.start_link(fn -> %{} end)
      {:ok, server_pid} = Gaoxy.HTTP.start_link(plug: {MoonshotUpstream, []}, port: 0)
      %{local: {:ok, {_ip, port}}} = Gaoxy.info(server_pid, :http)

      previous_store = Application.get_env(:backplane, :router_test_moonshot_store)
      Application.put_env(:backplane, :router_test_moonshot_store, store)

      on_exit(fn ->
        restore_env(:router_test_moonshot_store, previous_store)

        try do
          Gaoxy.stop(server_pid)
        catch
          :exit, _ -> :ok
        end

        try do
          Agent.stop(store)
        catch
          :exit, _ -> :ok
        end
      end)

      {:ok, provider} =
        Provider.create(%{
          name: "moonshot-cn-anthropic-router",
          credential: "router-openai-cred",
          preset_key: "moonshot-cn"
        })

      {:ok, api} =
        ProviderApi.create(%{
          provider_id: provider.id,
          api_surface: :anthropic,
          base_url: "http://localhost:#{port}/anthropic"
        })

      {:ok, model} =
        ProviderModel.create(%{
          provider_id: provider.id,
          model: "kimi-k2.7-code",
          source: :manual
        })

      {:ok, _surface} =
        ProviderModelSurface.create(%{
          provider_model_id: model.id,
          provider_api_id: api.id,
          enabled: true
        })

      conn =
        llm_request(:post, "/v1/messages", %{
          "model" => "moonshot-cn-anthropic-router/kimi-k2.7-code",
          "messages" => [%{"role" => "user", "content" => "hi"}],
          "max_tokens" => 100,
          "thinking" => %{"type" => "disabled"}
        })

      assert conn.status == 400
      assert json_body(conn)["error"]["message"] =~ "invalid thinking"

      request = Agent.get(store, & &1)
      assert request.body["model"] == "kimi-k2.7-code"
      assert request.body["thinking"] == %{"type" => "disabled"}
    end

    test "rejects OpenAI Codex OAuth chat completions without upstream" do
      credential = "router-codex-cred-#{System.unique_integer([:positive])}"
      expires_at = System.system_time(:millisecond) + 60 * 60 * 1000

      {:ok, _} =
        Credentials.store_device_token(
          credential,
          "openai_oauth",
          %{
            "type" => "codex_device_oauth",
            "auth_mode" => "chatgpt",
            "id_token" => "codex-id-token",
            "access_token" => "chatgpt-access-token",
            "refresh_token" => "refresh-token",
            "expires_at" => expires_at
          },
          %{"account_id" => "acc-123"}
        )

      {:ok, provider} =
        Provider.create(%{
          name: "openai-codex-router",
          credential: credential,
          preset_key: "openai-codex"
        })

      {:ok, api} =
        ProviderApi.create(%{
          provider_id: provider.id,
          api_surface: :openai,
          base_url: "https://api.example.invalid/v1"
        })

      {:ok, model} =
        ProviderModel.create(%{
          provider_id: provider.id,
          model: "gpt-5.5",
          source: :discovered
        })

      ProviderModelSurface.create(%{
        provider_model_id: model.id,
        provider_api_id: api.id,
        enabled: true
      })

      ModelResolver.clear_cache()

      resource_token = resource_token!(:v1, ["llm::invoke"], [:v1])

      conn =
        public_authenticated_llm_request(
          :post,
          "/v1/chat/completions",
          resource_token.value,
          %{
            "model" => "openai-codex-router/gpt-5.5",
            "stream" => true,
            "max_tokens" => 100,
            "messages" => [%{"role" => "user", "content" => "hi"}]
          }
        )

      assert conn.status == 400
      body = Formata.JSON.decode!(conn.resp_body)

      assert body["error"]["type"] == "unsupported_api_surface"
      assert body["error"]["code"] == "codex_requires_responses_api"
    end
  end

  describe "rate limiting" do
    test "returns 429 with anthropic error shape when rate limited" do
      provider =
        create_provider_model(
          "anthropic-rl",
          :anthropic,
          "claude-sonnet",
          "router-anthropic-rl-cred",
          rpm_limit: 1
        )

      RateLimiter.check(provider.id, 1)

      conn =
        llm_request(:post, "/v1/messages", %{
          "model" => "anthropic-rl/claude-sonnet",
          "messages" => [%{"role" => "user", "content" => "hi"}],
          "max_tokens" => 10
        })

      assert conn.status == 429
      body = json_body(conn)
      assert body["type"] == "error"
      assert body["error"]["type"] == "rate_limit_error"
      assert Plug.Conn.get_resp_header(conn, "retry-after") != []
    end

    test "returns 429 with openai error shape when rate limited" do
      provider =
        create_provider_model(
          "openai-rl",
          :openai,
          "gpt-4o",
          "router-openai-rl-cred",
          rpm_limit: 1
        )

      RateLimiter.check(provider.id, 1)

      conn =
        llm_request(:post, "/v1/chat/completions", %{
          "model" => "openai-rl/gpt-4o",
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      assert conn.status == 429
      body = json_body(conn)
      assert is_map(body["error"])
      assert body["error"]["type"] == "rate_limit_error"
      assert body["error"]["code"] == "rate_limit_exceeded"
      assert Plug.Conn.get_resp_header(conn, "retry-after") != []
    end
  end

  describe "router GET /v1/models" do
    test "returns aggregated model list in OpenAI format" do
      create_provider_model(
        "anthropic-prod",
        :anthropic,
        "claude-sonnet",
        "router-anthropic-cred"
      )

      conn = llm_request(:get, "/v1/models")

      assert conn.status == 200
      body = json_body(conn)
      assert Map.keys(body) |> Enum.sort() == ["data", "object"]
      assert is_list(body["data"])
    end

    test "includes prefixed model ids" do
      create_provider_model(
        "anthropic-prod",
        :anthropic,
        "claude-sonnet",
        "router-anthropic-cred"
      )

      conn = llm_request(:get, "/v1/models")
      body = json_body(conn)

      ids = Enum.map(body["data"], & &1["id"])
      assert "anthropic-prod/claude-sonnet" in ids
    end

    test "includes custom alias entries for available targets" do
      create_provider_model("anthropic-prod", :anthropic, "claude-haiku", "router-anthropic-cred")
      {:ok, _alias} = ModelAlias.put("coding", "claude-haiku")

      conn = llm_request(:get, "/v1/models")
      body = json_body(conn)

      ids = Enum.map(body["data"], & &1["id"])
      assert "coding" in ids
    end

    test "includes unqualified models for configured providers" do
      provider =
        create_provider_model(
          "provider-aliases",
          :anthropic,
          "claude-haiku",
          "router-anthropic-cred"
        )

      create_provider_model(
        "plain-provider",
        :anthropic,
        "claude-sonnet",
        "router-anthropic-cred"
      )

      assert :ok = ModelAlias.add_provider(provider.name)

      conn = llm_request(:get, "/v1/models")
      body = json_body(conn)

      ids = Enum.map(body["data"], & &1["id"])
      assert "claude-haiku" in ids
      refute "provider-aliases/claude-haiku" in ids
      assert "plain-provider/claude-sonnet" in ids
      refute "claude-sonnet" in ids

      assert {:ok, resolved_provider, "claude-haiku"} =
               ModelResolver.resolve(:anthropic, "provider-aliases/claude-haiku")

      assert resolved_provider.name == provider.name

      assert :ok = ModelAlias.remove_provider(provider.name)

      conn = llm_request(:get, "/v1/models")
      ids = conn |> json_body() |> Map.fetch!("data") |> Enum.map(& &1["id"])
      refute "claude-haiku" in ids
      assert "provider-aliases/claude-haiku" in ids
    end

    test "excludes models from disabled providers" do
      provider =
        create_provider_model(
          "anthropic-prod",
          :anthropic,
          "claude-sonnet",
          "router-anthropic-cred"
        )

      {:ok, _} = Provider.update(provider, %{enabled: false})

      conn = llm_request(:get, "/v1/models")
      body = json_body(conn)

      ids = Enum.map(body["data"], & &1["id"])
      refute "anthropic-prod/claude-sonnet" in ids
    end

    test "excludes models from soft-deleted providers" do
      provider =
        create_provider_model(
          "anthropic-prod",
          :anthropic,
          "claude-sonnet",
          "router-anthropic-cred"
        )

      {:ok, _} = Provider.soft_delete(provider)

      conn = llm_request(:get, "/v1/models")
      body = json_body(conn)

      ids = Enum.map(body["data"], & &1["id"])
      refute "anthropic-prod/claude-sonnet" in ids
    end

    test "returns empty list when no providers exist" do
      conn = llm_request(:get, "/v1/models")
      body = json_body(conn)

      assert body["object"] == "list"
      assert body["data"] == []
    end

    test "returns 404 for unknown route" do
      conn = llm_request(:get, "/v1/unknown")
      assert conn.status == 404
    end

    test "only includes entries that resolve on their enabled API surface" do
      create_provider_model("openai-listed", :openai, "gpt-listed", "router-openai-cred")

      provider =
        create_provider_model("openai-hidden", :openai, "gpt-hidden", "router-openai-cred")

      provider = Provider.get(provider.id)
      model = Enum.find(provider.models, &(&1.model == "gpt-hidden"))
      {:ok, _} = ProviderModel.update(model, %{enabled: false})
      ModelResolver.clear_cache()

      conn = llm_request(:get, "/v1/models")
      body = json_body(conn)
      ids = Enum.map(body["data"], & &1["id"])

      assert "openai-listed/gpt-listed" in ids
      refute "openai-hidden/gpt-hidden" in ids
    end
  end

  defp create_provider_model(name, api_surface, model_id, credential, opts \\ []) do
    attrs =
      %{
        name: name,
        credential: credential
      }
      |> Map.merge(Map.new(opts))

    {:ok, provider} = Provider.create(attrs)

    {:ok, api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: api_surface,
        base_url: "https://api.example.com/v1"
      })

    {:ok, model} =
      ProviderModel.create(%{
        provider_id: provider.id,
        model: model_id,
        source: :manual
      })

    {:ok, _surface} =
      ProviderModelSurface.create(%{
        provider_model_id: model.id,
        provider_api_id: api.id,
        enabled: true
      })

    provider
  end

  defp create_embedding_model(credential) do
    {:ok, _result} =
      Embedding.create_provider_with_model(%{
        "name" => "router-embedding",
        "credential" => credential,
        "enabled" => "true",
        "base_url" => "https://api.example.com/v1",
        "default_headers" => "{}",
        "model" => "text-embedding-3-small",
        "display_name" => "Text Embedding 3 Small",
        "model_enabled" => "true",
        "metadata" => "{}"
      })
  end

  defp resource_token!(resource, scopes, resources) do
    user = auth_user_fixture!()
    client = oauth_client_fixture!(resources: resources, scopes: scopes)
    resource_access_token_fixture!(user, client, scopes, resource)
  end

  defp pat_fixture!(attrs) do
    {:ok, client, token} =
      Backplane.Clients.issue_client(%{
        name: "PAT #{System.unique_integer([:positive])}",
        scopes: Keyword.fetch!(attrs, :scopes),
        active: true
      })

    {client, token}
  end
end
