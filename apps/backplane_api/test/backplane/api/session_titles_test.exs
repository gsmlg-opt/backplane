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

  alias Backplane.LLM.Titles
  alias Backplane.LLM.Titles.Config
  alias Backplane.Settings.Credentials

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, {owner, gated?}) do
      {:ok, json, conn} = read_body(conn)
      send(owner, {:title_request, conn.request_path, Formata.JSON.decode!(json)})

      if gated? do
        gate = make_ref()
        send(owner, {:title_upstream_ready, self(), gate})
        await_release(conn, owner, gate)
      else
        respond(conn)
      end
    end

    defp await_release(conn, owner, gate) do
      receive do
        {:release_title, ^gate} -> respond(conn)
        {:release_title, ^gate, usage} -> respond(conn, usage)
      after
        0 ->
          case Gaoxy.HTTP.poll_connection(conn, 10) do
            {progress, conn} when progress in [:pending, :more] ->
              await_release(conn, owner, gate)

            {:error, reason, conn} ->
              send(owner, {:title_upstream_disconnected, self(), reason})
              {:ok, conn} = Gaoxy.HTTP.abort(conn)
              halt(conn)
          end
      end
    end

    defp respond(conn, usage \\ %{input_tokens: 16, output_tokens: 3, total_tokens: 19}) do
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
        usage: usage
      }

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Formata.JSON.encode!(body))
    end
  end

  defmodule PublicEndpoint do
    def init(owner), do: owner

    def call(conn, owner) do
      send(owner, {:title_connection, self(), Plug.Conn.get_req_header(conn, "x-request-id")})
      Backplane.Api.Endpoint.call(conn, Backplane.Api.Endpoint.init([]))
    end
  end

  setup tags do
    previous = Settings.get("llm.titles.config")
    aliases = Settings.get(ModelAlias.setting_key())
    :ok = Settings.set("llm.titles.config", nil)

    {:ok, server} =
      Gaoxy.HTTP.start_link(plug: {Upstream, {self(), tags[:real_socket]}}, port: 0)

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

  describe "HTTP/1 connection lifecycle" do
    @describetag :real_socket

    setup do
      observe_titles()
      {:ok, _} = Config.save(nil, %{max_concurrency: 1, timeout_ms: 10_000})
      {_client, token} = issue(["llm::invoke"])
      endpoint = start_supervised!({Gaoxy.HTTP, plug: {PublicEndpoint, self()}, port: 0})
      %{local: {:ok, {_, port}}} = Gaoxy.info(endpoint, :http)
      %{port: port, token: token}
    end

    test "closing the client TCP socket cancels the gated upstream and releases the slot", ctx do
      {socket, id, owner, upstream, _gate, job} = held_title(ctx)
      owner_ref = Process.monitor(owner)
      upstream_ref = Process.monitor(upstream)
      task_ref = Process.monitor(job.task.pid)
      controller_ref = Process.monitor(job.controller)

      assert invoke("/api/llm/titles", ctx.token, json()).status == 429
      refute_received {:title_upstream_ready, _, _}
      assert :ok = :gen_tcp.close(socket)

      assert_receive {:title_upstream_disconnected, ^upstream, reason}, 2_000
      assert reason in [:closed, :econnreset]
      assert_receive {:DOWN, ^upstream_ref, :process, ^upstream, _}, 2_000
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, _}, 2_000
      assert_receive {:DOWN, ^task_ref, :process, _, _}, 2_000
      assert_receive {:DOWN, ^controller_ref, :process, _, _}, 2_000
      assert System.monotonic_time(:millisecond) < job.deadline

      assert_receive {:title_stop, ^id, %{"outcome" => "cancelled", "attempt_count" => 1}}, 2_000
      assert_title_clean(job)
      refute_received {:title_stop, ^id, _}

      {next_socket, next_id, _owner, next_upstream, next_gate, _job} = held_title(ctx)
      send(next_upstream, {:release_title, next_gate})
      assert recv_closed(next_socket, "") =~ "HTTP/1.1 200"
      assert_receive {:title_stop, ^next_id, %{"outcome" => "success", "attempt_count" => 1}}
      assert :ok = :gen_tcp.close(next_socket)
    end

    test "disconnect wins against queued completion and accounts for completed usage once", ctx do
      {socket, id, owner, upstream, gate, job} = held_title(ctx)
      executor = Process.whereis(Titles.Executor)
      owner_ref = Process.monitor(owner)
      task_ref = Process.monitor(job.task.pid)
      controller_ref = Process.monitor(job.controller)
      assert 1 == :erlang.trace(owner, true, [:send, {:tracer, self()}])
      :ok = :sys.suspend(executor)

      try do
        assert :ok = :gen_tcp.close(socket)

        assert_receive {:trace, ^owner, :send, {:"$gen_cast", {:cancel, _}}, receiver}, 2_000
        assert receiver in [executor, Titles.Executor]

        send(upstream, {:release_title, gate})
        assert_receive {:DOWN, ^task_ref, :process, _, :normal}, 2_000
      after
        :sys.resume(executor)
        if Process.alive?(owner), do: :erlang.trace(owner, false, [:send])
      end

      assert_receive {:DOWN, ^owner_ref, :process, ^owner, _}, 2_000
      assert_receive {:DOWN, ^controller_ref, :process, _, _}, 2_000

      assert_receive {:title_stop, ^id,
                      %{
                        "outcome" => "cancelled",
                        "attempt_count" => 1,
                        "input_tokens" => 16,
                        "output_tokens" => 3,
                        "total_tokens" => 19
                      }},
                     2_000

      assert_title_clean(job)
      refute_received {:title_stop, ^id, _}
    end

    test "a malformed provider response returns 502 and preserves the next pipelined title",
         ctx do
      {socket, first_id, owner, upstream, gate, _job} = held_title(ctx, "keep-alive")
      handler_id = {__MODULE__, :pipeline, make_ref()}

      :ok =
        :telemetry.attach(
          handler_id,
          [:hell, :connection, :recv],
          fn _, _, _, {owner, test} ->
            if self() == owner, do: send(test, {:title_pipeline_read, owner})
          end,
          {owner, self()}
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      second_id = Ecto.UUID.generate()
      :ok = send_title(socket, ctx.token, second_id, "close")
      # The first title is still gated, so only a probe can consume these bytes.
      assert_receive {:title_pipeline_read, ^owner}, 2_000
      send(upstream, {:release_title, gate, %{input_tokens: 16, input_tokens_details: 1}})

      assert_receive {:title_connection, ^owner, [^second_id]}, 2_000
      assert_receive {:title_request, "/gateway/v1/responses", _}, 2_000
      assert_receive {:title_upstream_ready, upstream, gate}, 2_000
      send(upstream, {:release_title, gate})

      response = recv_closed(socket, "")
      assert response =~ "HTTP/1.1 502"
      assert response =~ "upstream_failed"
      assert response =~ "HTTP/1.1 200"
      assert response =~ first_id
      assert response =~ second_id
      assert :ok = :gen_tcp.close(socket)
    end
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

  defp observe_titles do
    app = :backplane_telemetry

    for {key, value} <- [
          observability_v2_enabled: true,
          observability_v2_llm_write: true,
          observability_v2_test_disabled: false
        ] do
      previous = Application.fetch_env(app, key)
      Application.put_env(app, key, value)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(app, key, value)
          :error -> Application.delete_env(app, key)
        end
      end)
    end

    owner = self()
    handler_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler_id,
        [:backplane, :llm_proxy, :request, :stop],
        fn _, _, %{attributes: attrs}, owner ->
          if attrs["operation"] == "titles.generate",
            do: send(owner, {:title_stop, attrs["request_id"], attrs})
        end,
        owner
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp held_title(%{port: port, token: token}, connection \\ "close") do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2_000)
    id = Ecto.UUID.generate()
    :ok = send_title(socket, token, id, connection)

    assert_receive {:title_connection, owner, [^id]}, 2_000
    assert_receive {:title_request, "/gateway/v1/responses", %{"model" => "gpt-6-luna"}}, 2_000
    assert_receive {:title_upstream_ready, upstream, gate}, 2_000
    assert [job] = Titles.Executor |> :sys.get_state() |> Map.values()
    {socket, id, owner, upstream, gate, job}
  end

  defp send_title(socket, token, id, connection) do
    body = json(id)

    :gen_tcp.send(socket, [
      "POST /api/llm/titles HTTP/1.1\r\nhost: 127.0.0.1\r\nconnection: ",
      connection,
      "\r\nauthorization: Bearer ",
      token,
      "\r\nx-request-id: ",
      id,
      "\r\ncontent-type: application/json\r\ncontent-length: ",
      Integer.to_string(byte_size(body)),
      "\r\n\r\n",
      body
    ])
  end

  defp assert_title_clean(job) do
    assert :sys.get_state(Titles.Executor) == %{}
    assert Task.Supervisor.children(Titles.TaskSupervisor) == []
    assert Process.read_timer(job.timer) == false
  end

  defp recv_closed(socket, acc) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, bytes} -> recv_closed(socket, acc <> bytes)
      {:error, :closed} -> acc
      {:error, reason} -> flunk("title response read failed: #{inspect(reason)}")
    end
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
