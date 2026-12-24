defmodule Backplane.Api.HostApiServicesTest do
  use Backplane.Api.ChannelCase, async: false

  import Plug.Conn, except: [push: 3]

  alias Backplane.{Clients, Embedding}
  alias Backplane.HostAgent.ApiForwarder
  alias Backplane.HostApi.Transport

  alias Backplane.LLM.{
    HostServices,
    ModelAlias,
    ModelResolver,
    Provider,
    ProviderApi,
    ProviderModel,
    ProviderModelSurface,
    ProxyPlug,
    RateLimiter
  }

  alias Backplane.Proxy.{Pool, Upstreams}
  alias Backplane.Registry.ToolRegistry
  alias Backplane.Settings.Credentials
  alias Backplane.Skills.Hosts

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(%{method: "POST"} = conn, {owner, :mcp}) do
      {:ok, body, conn} = read_body(conn)
      rpc = Formata.JSON.decode!(body)

      send(
        owner,
        {:local_rpc, conn.request_path, rpc["method"], get_req_header(conn, "mcp-session-id")}
      )

      conn = put_resp_content_type(conn, "application/json")

      respond = fn conn, result ->
        result =
          if get_req_header(conn, "mcp-protocol-version") == ["2026-07-28"],
            do: Map.put(result, :resultType, "complete"),
            else: result

        send_resp(
          conn,
          200,
          Formata.JSON.encode!(%{jsonrpc: "2.0", id: rpc["id"], result: result})
        )
      end

      case rpc["method"] do
        "server/discover" ->
          respond.(conn, %{
            resultType: "complete",
            supportedVersions: ["2026-07-28"],
            capabilities: %{tools: %{}},
            ttlMs: 0,
            cacheScope: "private",
            _meta: %{"io.modelcontextprotocol/serverInfo" => %{name: "local", version: "1"}}
          })

        "initialize" ->
          respond.(put_resp_header(conn, "mcp-session-id", "agent-session"), %{
            protocolVersion: "2025-11-25",
            serverInfo: %{name: "local", version: "1"},
            capabilities: %{tools: %{}}
          })

        "notifications/initialized" ->
          send_resp(conn, 202, "")

        "tools/list" ->
          respond.(conn, %{
            tools: [%{name: "echo", description: "Echo", inputSchema: %{type: "object"}}]
          })

        "tools/call" ->
          respond.(conn, %{content: [%{type: "text", text: rpc["params"]["arguments"]["value"]}]})

        "ping" ->
          respond.(conn, %{})
      end
    end

    def call(conn, {owner, :mcp}) do
      send(owner, {:local_method, conn.method, conn.request_path})
      send_resp(conn, 405, "")
    end

    def call(conn, {owner, :raw_echo}) do
      {:ok, body, conn} = read_body(conn)
      send(owner, {:raw_upstream, body})
      send_resp(conn, 200, body)
    end

    def call(conn, {owner, response}) do
      {:ok, body, conn} = read_body(conn)

      send(
        owner,
        {:upstream, conn.request_path, conn.query_string, conn.req_headers,
         Formata.JSON.decode!(body)}
      )

      case response do
        {:json, status, body} ->
          conn
          |> put_resp_content_type("application/json")
          |> put_resp_header("x-local-api", "yes")
          |> send_resp(status, body)

        {:stream, chunks} ->
          conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)

          Enum.reduce(chunks, conn, fn bytes, conn ->
            {:ok, conn} = chunk(conn, bytes)
            conn
          end)

        {:untyped_stream, bytes} ->
          {:ok, conn} = conn |> send_chunked(200) |> chunk(bytes)
          conn
      end
    end
  end

  defmodule ClosedDownstream do
    defdelegate read_req_body(state, opts), to: Plug.Adapters.Test.Conn
    defdelegate send_chunked(state, status, headers), to: Plug.Adapters.Test.Conn
    def chunk(_state, _body), do: {:error, :closed}
  end

  setup do
    {:ok, host, host_token, token} =
      Hosts.create_agent_with_token(%{"name" => "host-api-integration"})

    {:ok, socket} =
      connect(Backplane.Api.HostAgentSocket, %{"host_id" => host.id},
        connect_info: %{x_headers: [{"x-backplane-host-token", token}]}
      )

    {:ok, _, socket} =
      subscribe_and_join(socket, "host_agent:#{host.id}", %{
        "host_api" => %{"protocol" => "host_api.v1"}
      })

    assert_push("api_services", inventory)
    owner = self()

    forwarder =
      start_supervised!(
        {ApiForwarder,
         channel: socket.channel_pid,
         push: fn frame ->
           ref = make_ref()
           send(owner, {:frame, self(), ref, frame})

           receive do
             {^ref, result} -> result
           after
             5_000 -> {:error, :timeout}
           end
         end}
      )

    register(socket, forwarder, inventory)

    {:ok, _, client_token} =
      Clients.issue_client(%{name: "host-api-client", scopes: ["llm::invoke"], active: true})

    ModelResolver.clear_cache()
    RateLimiter.reset()
    :ok = Backplane.Settings.set(ModelAlias.setting_key(), %{})
    :ok = Backplane.Settings.set(ModelAlias.provider_setting_key(), [])
    on_exit(fn -> ModelResolver.clear_cache() end)

    %{
      host: host,
      host_token: host_token,
      socket: socket,
      forwarder: forwarder,
      token: client_token
    }
  end

  test "embedding traverses the authenticated channel, injects only upstream credentials and uses the exact endpoint",
       c do
    response = Formata.JSON.encode!(%{data: [%{embedding: [0.1, 0.2]}]})
    url = upstream({:json, 200, response}) <> "/custom/encode?purpose=host"
    service = service(c, %{"openai_embeddings" => url})
    {:ok, _} = Credentials.store("host-api-key", "local-key", "llm")

    {:ok, %{provider: provider, model: model}} =
      Embedding.create_provider_with_model(%{
        "name" => "host-embedding",
        "host_service_id" => service.id,
        "credential" => "host-api-key",
        "enabled" => true,
        "model" => "local-vector",
        "model_enabled" => true
      })

    model_id = Embedding.model_id(%{model | provider: provider})
    result = request(c, "/v1/embeddings", %{model: model_id, input: ["hello"]}) |> complete(c)
    assert result.status == 200
    assert result.resp_body == response
    assert get_resp_header(result, "x-local-api") == ["yes"]
    assert_receive {:upstream, "/custom/encode", "purpose=host", headers, body}
    assert body == %{"model" => "local-vector", "input" => ["hello"]}
    assert {"authorization", "Bearer local-key"} in headers
    refute {"authorization", "Bearer #{c.token}"} in headers
    refute Enum.any?(headers, fn {name, _} -> name in ["x-api-key", "cookie"] end)

    task =
      Task.async(fn ->
        Backplane.LLM.Router.memory_request(:embedding, %{model: model_id, input: ["hello"]}, [])
      end)

    assert_push("api_request", %{"timeout_ms" => 120_000} = payload)
    assert :ok = ApiForwarder.request(c.forwarder, payload)
    assert %{status: 200} = complete(task, c)
  end

  test "Memory streams Responses through the host with a one-hour connection limit", c do
    data = ~s(data: {"type":"response.output_text.delta","delta":"ok"}\n\n)
    service = service(c, %{"openai_responses" => upstream({:stream, [data]}) <> "/responses"})
    model = llm_model(service, :openai_responses, :openai)
    owner = self()

    task =
      Task.async(fn ->
        Backplane.LLM.Router.memory_request(
          :responses,
          %{model: model, input: "hello", stream: true},
          [],
          &send(owner, {:memory_chunk, &1})
        )
      end)

    assert_push("api_request", %{"timeout_ms" => 3_600_000} = payload)
    assert :ok = ApiForwarder.request(c.forwarder, payload)
    assert %{status: 200} = complete(task, c)
    assert_received {:memory_chunk, "data: " <> _}
  end

  for {api, path, family, stream?} <- [
        {:openai_chat_completions, "/v1/chat/completions", :openai, false},
        {:openai_responses, "/v1/responses", :openai, true},
        {:anthropic_messages, "/v1/messages", :anthropic, true}
      ] do
    @api api
    @path path
    @family family
    @stream stream?
    test "routes #{@api} through the host and restores the requested model", c do
      response =
        if @stream do
          # The model field is deliberately split across independent HTTP writes.
          {:stream,
           [
             "data: {\"model\":\"local",
             "-chat\",\"text\":\"hello\"}\n\n",
             "data: [DONE]\n\n",
             "data: {\"partial\":"
           ]}
        else
          {:json, 200, Formata.JSON.encode!(%{model: "local-chat", choices: []})}
        end

      service = service(c, %{to_string(@api) => upstream(response) <> "/native/inference"})
      model = llm_model(service, @api, @family)

      result =
        request(c, @path, %{
          model: model,
          stream: @stream,
          messages: [],
          input: "hello",
          max_tokens: 10
        })
        |> complete(c)

      assert result.status == 200

      if @stream do
        assert result.state == :chunked
        assert result.resp_body =~ "\"model\":\"#{model}\""
        assert result.resp_body =~ "data: [DONE]\n\n"
        assert String.ends_with?(result.resp_body, "data: {\"partial\":")
      else
        assert Formata.JSON.decode!(result.resp_body)["model"] == model
      end

      assert_receive {:upstream, "/native/inference", "", headers, body}
      assert body["model"] == "local-chat"

      refute Enum.any?(headers, fn {name, _} ->
               name in ["authorization", "x-api-key", "cookie"]
             end)
    end
  end

  test "a Responses stream missing its type is streamed and mapped through the host", c do
    bytes = ~s(data: {"type":"response.completed","response":{"model":"local-chat"}}\n\n)
    service = service(c, %{"openai_responses" => upstream({:untyped_stream, bytes})})
    model = llm_model(service, :openai_responses, :openai)

    result =
      request(c, "/v1/responses", %{model: model, stream: true, input: "hello"}) |> complete(c)

    assert result.status == 200
    assert result.state == :chunked
    assert get_resp_header(result, "content-type") == ["text/event-stream"]
    assert result.resp_body =~ ~s("model":"#{model}")
    assert result.resp_body =~ "response.completed"
  end

  test "preserves upstream errors and stops routing after a service is disabled", c do
    response = ~s({"error":{"message":"local capacity"}})

    service =
      service(c, %{"openai_chat_completions" => upstream({:json, 429, response}) <> "/busy"})

    model = llm_model(service, :openai_chat_completions, :openai)
    result = request(c, "/v1/chat/completions", %{model: model}) |> complete(c)
    assert result.status == 429
    assert result.resp_body == response
    assert {:ok, _} = HostServices.update(service, %{enabled: false})
    assert_push("api_services", inventory)
    register(c.socket, c.forwarder, inventory)
    result = request(c, "/v1/chat/completions", %{model: model}) |> complete(c)
    assert result.status == 503
    refute_push("api_request", _)
  end

  test "endpoint updates retire pending work and require the new inventory registration", c do
    url = upstream({:json, 200, ~s({"data":[]})}) <> "/updated/encode"
    service = service(c, %{"openai_embeddings" => "http://127.0.0.1:1/old"})

    payload = %{
      "api" => "openai_embeddings",
      "headers" => [],
      "body_base64" => Base.encode64("{}")
    }

    {:ok, id} = Transport.open(c.host.id, service.id, 1, payload)
    assert_push("api_request", _)
    {:ok, updated} = HostServices.update(service, %{endpoints: %{"openai_embeddings" => url}})
    assert_push("api_services", inventory)
    assert_receive {:host_api_error, ^id, :service_unavailable}
    assert_push("api_cancel", %{"request_id" => ^id})

    assert {:error, :service_unavailable} =
             Transport.open(c.host.id, service.id, updated.revision, payload)

    register(c.socket, c.forwarder, inventory)

    {:ok, %{provider: provider, model: model}} =
      Embedding.create_provider_with_model(%{
        "name" => "updated-embedding",
        "host_service_id" => service.id,
        "enabled" => true,
        "model" => "vector",
        "model_enabled" => true
      })

    result =
      request(c, "/v1/embeddings", %{
        model: Embedding.model_id(%{model | provider: provider}),
        input: "hello"
      })
      |> complete(c)

    assert result.status == 200
    assert_receive {:upstream, "/updated/encode", _, _, _}
  end

  test "downstream write failure cancels the remote call without acknowledging more bytes", c do
    service =
      service(c, %{
        "openai_responses" =>
          upstream({:stream, ["data: {\"model\":\"local-chat\"}\n\n"]}) <> "/stream"
      })

    model = llm_model(service, :openai_responses, :openai)
    task = request(c, "/v1/responses", %{model: model, stream: true}, closed_downstream: true)
    result = complete(task, c)
    assert result.private.relayixir_downstream_disconnected

    id =
      receive do
        {:cancelled, id} ->
          id

        %Phoenix.Socket.Message{event: "api_cancel", payload: %{"request_id" => id}} ->
          :ok = ApiForwarder.cancel(c.forwarder, id)
          id
      after
        1_000 -> flunk("downstream failure did not cancel the remote request")
      end

    assert {:error, :not_found} = Transport.ack(id)
  end

  test "requires declaration, authenticated ownership and active host credentials", c do
    service = service(c, %{"openai_responses" => "http://127.0.0.1:1/responses"})

    payload = %{
      "api" => "openai_responses",
      "headers" => [],
      "body_base64" => Base.encode64("{}")
    }

    assert {:error, :not_connected} = Transport.open(Ecto.UUID.generate(), service.id, 1, payload)
    assert {:ok, id} = Transport.open(c.host.id, service.id, 1, payload)
    assert_push("api_request", _)

    ref =
      push(c.socket, "api_response", %{
        "request_id" => id,
        "type" => "headers",
        "status" => 200,
        "headers" => []
      })

    assert_receive {:host_api_frame, ^id, {:headers, 200, []}}
    refute_reply(ref, :ok, _, 20)
    :ok = Transport.ack(id)
    assert_reply(ref, :ok, _)
    {:ok, _} = Hosts.revoke_auth_token_for_agent(c.host, c.host_token.id)
    ref = push(c.socket, "api_response", %{"request_id" => id, "type" => "done"})
    assert_reply(ref, :error, %{"code" => "unauthorized"})
    assert_receive {:host_api_error, ^id, :not_connected}
    assert {:error, :not_connected} = Transport.open(c.host.id, service.id, 1, payload)
  end

  test "legacy agents keep Llama endpoints when MCP is configured", c do
    url = "http://localhost:8181"
    service = service(c, %{"mcp" => url <> "/mcp", "openai_responses" => url <> "/responses"})

    assert {:error, :service_unavailable} =
             Backplane.HostApi.McpClient.request(
               %{service_id: service.id, revision: 1},
               %{method: :post, headers: [], body: "{}"},
               []
             )

    assert {:ok, id} =
             Transport.open(c.host.id, service.id, 1, %{
               "api" => "openai_responses",
               "headers" => [],
               "body" => "{}"
             })

    assert_push("api_request", %{"request_id" => ^id})
    :ok = Transport.cancel(id)
  end

  for {version, first_method, session} <- [
        {"2025-11-25", "initialize", ["agent-session"]},
        {"2026-07-28", "server/discover", []}
      ] do
    @tag version: version, first_method: first_method, session: session
    test "a host MCP upstream discovers and calls shared tools through the agent socket (#{version})",
         %{version: version, first_method: first_method, session: session} do
      {:ok, host, _, token} = Hosts.create_agent_with_token(%{"name" => "mcp-socket"})
      url = upstream(:mcp) <> "/custom/tools"

      {:ok, service} =
        HostServices.create(%{host_id: host.id, name: "toolbox", endpoints: %{"mcp" => url}})

      connect_agent(host, token, service)

      {:ok, upstream} =
        Upstreams.create(%{
          name: "test-local",
          prefix: "localfixture",
          protocol_version: version,
          transport: "http",
          host_service_id: service.id
        })

      {:ok, pid} = Pool.start_upstream(Upstreams.runtime_config(upstream))

      try do
        assert_receive {:local_rpc, "/custom/tools", ^first_method, []}, 3000
        assert_receive {:local_rpc, "/custom/tools", "tools/list", ^session}, 3000
        eventually(fn -> ToolRegistry.resolve("localfixture::echo") != :not_found end)
        assert {:upstream, ^pid, tool, timeout} = ToolRegistry.resolve("localfixture::echo")

        assert {:ok, %{"content" => [%{"text" => "from host"}]}} =
                 Backplane.Proxy.Upstream.forward(pid, tool, %{"value" => "from host"}, timeout)

        assert_receive {:local_rpc, "/custom/tools", "tools/call", ^session}
        {:ok, _} = HostServices.update(service, %{enabled: false})
        eventually(fn -> ToolRegistry.resolve("localfixture::echo") == :not_found end)
      after
        Pool.stop_upstream(pid)
      end
    end
  end

  test "real host socket callbacks register, stream large responses and receive configuration changes",
       c do
    {:ok, host, _, token} = Hosts.create_agent_with_token(%{"name" => "real-host-api-socket"})
    event = Formata.JSON.encode!(%{model: "local-chat", text: String.duplicate("x", 100_000)})
    upstream_url = upstream({:stream, ["data: " <> event <> "\n\n", "data: [DONE]\n\n"]})

    {:ok, service} =
      HostServices.create(%{
        host_id: host.id,
        name: "real-socket-service",
        endpoints: %{"openai_chat_completions" => upstream_url <> "/real/chat"}
      })

    model = llm_model(service, :openai_chat_completions, :openai)

    port = connect_agent(host, token, service)

    for path <- ["/real/chat", "/real/updated"] do
      if path == "/real/updated" do
        {:ok, _} =
          HostServices.update(service, %{
            endpoints: %{"openai_chat_completions" => upstream_url <> path}
          })

        eventually(fn -> ready_revision(host.id, service.id) == 2 end)
      end

      assert {:ok, response} =
               Backplane.HTTPClient.post("http://127.0.0.1:#{port}/v1/chat/completions",
                 headers: [{"authorization", "Bearer #{c.token}"}],
                 json: %{model: model, stream: true},
                 retry: false,
                 decode_body: false,
                 receive_timeout: 5_000
               )

      assert response.status == 200
      assert response.body =~ "\"model\":\"#{model}\""
      assert response.body =~ String.duplicate("x", 100_000)
      assert String.ends_with?(response.body, "data: [DONE]\n\n")
      assert_receive {:upstream, ^path, "", _, %{"model" => "local-chat"}}
    end
  end

  @tag :tmp_dir
  test "real ETF agent registers v2 inventory, streams raw bodies and installs a selected bundle",
       %{tmp_dir: tmp_dir} do
    {:ok, host, host_token, token} = Hosts.create_agent_with_token(%{"name" => "etf-host-api"})
    url = upstream(:raw_echo) <> "/raw"

    {:ok, service} =
      HostServices.create(%{
        host_id: host.id,
        name: "raw",
        endpoints: %{"openai_embeddings" => url}
      })

    endpoint =
      start_supervised!(
        Supervisor.child_spec(
          {Gaoxy.HTTP, plug: {Backplane.Api.Endpoint, []}, ip: {127, 0, 0, 1}, port: 0},
          id: :etf_public
        )
      )

    %{local: {:ok, {_, port}}} = Gaoxy.info(endpoint, :http)

    unless Process.whereis(Backplane.HostAgent.ApiForwarderSupervisor) do
      start_supervised!(
        {DynamicSupervisor,
         name: Backplane.HostAgent.ApiForwarderSupervisor, strategy: :one_for_one}
      )
    end

    config = %{
      host_id: host.id,
      token: token,
      wire_format: "etf_v1",
      socket_url: "ws://127.0.0.1:#{port}/host-agent/socket/websocket?host_id=#{host.id}",
      interval_ms: 60_000
    }

    assert {:ok,
            %{socket: socket, channel: channel, capabilities: %{skill_bundle: "skill_bundle.v2"}}} =
             Backplane.HostAgent.Connector.connect(config)

    on_exit(fn ->
      if Process.alive?(socket), do: Backplane.HostAgent.Channel.retire_socket(socket)
    end)

    eventually(fn -> ready_revision(host.id, service.id) == 1 end)
    assert get_in(:sys.get_state(Transport), [:connections, host.id, :protocol]) == "host_api.v2"

    for bytes <- ["ZGF0YQ==", :binary.copy(<<255, 0, 131, 80>>, 24_576) <> <<0, 1>>] do
      {:ok, id} =
        Transport.open(host.id, service.id, 1, %{
          "api" => "openai_embeddings",
          "headers" => [],
          "body" => bytes
        })

      assert_receive {:raw_upstream, ^bytes}, 5_000
      assert_receive {:host_api_frame, ^id, {:headers, 200, _}}, 5_000
      refute_receive {:host_api_frame, ^id, _}, 20
      :ok = Transport.ack(id)
      assert collect_raw_chunks(id, []) == bytes
    end

    install_raw_bundle(host, channel, tmp_dir)

    # Revoke while the HTTP upstream has already executed and its headers await a consumer ACK.
    payload = %{"api" => "openai_embeddings", "headers" => [], "body" => "run-once"}
    {:ok, id} = Transport.open(host.id, service.id, 1, payload)
    assert_receive {:raw_upstream, "run-once"}, 5_000
    assert_receive {:host_api_frame, ^id, {:headers, 200, _}}, 5_000
    {:ok, _} = Hosts.revoke_auth_token_for_agent(host, host_token.id)
    :ok = Transport.ack(id)
    assert_receive {:host_api_error, ^id, :not_connected}, 5_000
    assert {:error, :not_found} = Transport.ack(id)
    assert {:error, :not_connected} = Transport.open(host.id, service.id, 1, payload)
    refute_receive {:raw_upstream, _}, 100
  end

  defp connect_agent(host, token, service) do
    endpoint =
      start_supervised!(
        Supervisor.child_spec(
          {Gaoxy.HTTP, plug: {Backplane.Api.Endpoint, []}, ip: {127, 0, 0, 1}, port: 0},
          id: :host_api_public
        )
      )

    %{local: {:ok, {_, port}}} = Gaoxy.info(endpoint, :http)

    unless Process.whereis(Backplane.HostAgent.ApiForwarderSupervisor) do
      start_supervised!(
        {DynamicSupervisor,
         name: Backplane.HostAgent.ApiForwarderSupervisor, strategy: :one_for_one}
      )
    end

    socket =
      start_supervised!(
        {Phoenix.SocketClient,
         name: __MODULE__.LiveSocket,
         url: "ws://127.0.0.1:#{port}/host-agent/socket/websocket?host_id=#{host.id}",
         headers: [{"X-Backplane-Host-Token", token}],
         reconnect?: false,
         default_channel_module: Backplane.HostAgent.AgentChannel}
      )

    eventually(fn -> Phoenix.SocketClient.connected?(socket) end)
    assert {:ok, _, _channel} = Backplane.HostAgent.Channel.join(socket, host.id)
    eventually(fn -> ready_revision(host.id, service.id) == 1 end)

    port
  end

  defp install_raw_bundle(host, channel, tmp_dir) do
    setting = "skills.blob.local_root"
    previous = Backplane.Settings.get(setting)
    :ets.insert(:backplane_settings, {setting, Path.join(tmp_dir, "blobs")})
    on_exit(fn -> :ets.insert(:backplane_settings, {setting, previous}) end)

    asset = <<0, 255, 131, 80>> <> :crypto.strong_rand_bytes(65_536)
    archive = Path.join(tmp_dir, "raw-bundle.tar.gz")

    entries = [
      {~c"raw-bundle/SKILL.md",
       "---\nname: raw-bundle\ndescription: ETF test\n---\n# Raw bundle\n"},
      {~c"raw-bundle/asset.bin", asset}
    ]

    :ok = :erl_tar.create(String.to_charlist(archive), entries, [:compressed])
    {:ok, skill} = Backplane.Skills.ingest_archive(archive, [])
    {:ok, _} = Backplane.Skills.Assignments.assign_skill(host, skill, %{"targets" => ["agents"]})

    assert {:ok, %{"skills" => desired}} =
             Backplane.HostAgent.Channel.push(channel, "get_desired", %{})

    selected = Enum.find(desired, &(&1["id"] == skill.id))
    assert selected["checksum"] == "sha256:" <> skill.content_hash
    target = Path.join(tmp_dir, "installed")

    config = %{
      host_id: host.id,
      channel: channel,
      skill_bundle_protocol: "skill_bundle.v2",
      work_dir: Path.join(tmp_dir, "work"),
      targets: [%{name: "agents", path: target, enabled: true}]
    }

    assert {:ok, ["agents"]} = Backplane.HostAgent.Installer.install(selected, config)
    assert File.read!(Path.join([target, skill.slug, "asset.bin"])) == asset
  end

  defp collect_raw_chunks(id, acc) do
    receive do
      {:host_api_frame, ^id, {:chunk, bytes}} ->
        assert byte_size(bytes) <= 48 * 1024
        :ok = Transport.ack(id)
        collect_raw_chunks(id, [bytes | acc])

      {:host_api_frame, ^id, :done} ->
        :ok = Transport.ack(id)
        IO.iodata_to_binary(Enum.reverse(acc))
    after
      5_000 -> flunk("ETF host response did not complete")
    end
  end

  defp ready_revision(host, service),
    do: get_in(:sys.get_state(Transport), [:connections, host, :ready, service])

  defp eventually(check, attempts \\ 200)
  defp eventually(check, 0), do: assert(check.())

  defp eventually(check, attempts) do
    unless check.() do
      Process.sleep(10)
      eventually(check, attempts - 1)
    end
  end

  defp upstream(response) do
    server =
      start_supervised!(
        {Gaoxy.HTTP, plug: {Upstream, {self(), response}}, ip: {127, 0, 0, 1}, port: 0}
      )

    %{local: {:ok, {_, port}}} = Gaoxy.info(server, :http)
    "http://127.0.0.1:#{port}"
  end

  defp service(c, endpoints) do
    {:ok, service} =
      HostServices.create(%{host_id: c.host.id, name: "local-api", endpoints: endpoints})

    assert_push("api_services", inventory)
    register(c.socket, c.forwarder, inventory)
    service
  end

  defp register(socket, forwarder, inventory) do
    :ok = ApiForwarder.configure(forwarder, inventory)
    registrations = Enum.map(inventory["services"], &Map.take(&1, ["id", "revision"]))

    ref =
      push(socket, "api_services_registered", %{
        "protocol" => "host_api.v1",
        "services" => registrations
      })

    assert_reply(ref, :ok, _)
  end

  defp llm_model(service, api, family) do
    {:ok, provider} = Provider.create(%{name: "host-inference", host_service_id: service.id})

    {:ok, surface} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: family,
        native_protocols: [api]
      })

    {:ok, model} =
      ProviderModel.create(%{provider_id: provider.id, model: "local-chat", enabled: true})

    {:ok, _} =
      ProviderModelSurface.create(%{provider_model_id: model.id, provider_api_id: surface.id})

    ModelResolver.clear_cache()
    "host-inference/local-chat"
  end

  defp request(c, path, body, opts \\ []) do
    Task.async(fn ->
      Plug.Test.conn(:post, path, Formata.JSON.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> then(fn conn ->
        if path == "/v1/messages",
          do: put_req_header(conn, "x-api-key", c.token),
          else: put_req_header(conn, "authorization", "Bearer #{c.token}")
      end)
      |> put_req_header("cookie", "client-cookie-must-not-leak")
      |> then(fn conn ->
        if opts[:closed_downstream],
          do: %{conn | adapter: {ClosedDownstream, elem(conn.adapter, 1)}},
          else: conn
      end)
      |> ProxyPlug.call([])
    end)
  end

  defp complete(task, c, pending \\ %{}) do
    receive do
      %Phoenix.Socket.Message{event: "api_request", payload: payload} ->
        assert :ok = ApiForwarder.request(c.forwarder, payload)
        complete(task, c, pending)

      {:frame, worker, worker_ref, frame} ->
        ref = push(c.socket, "api_response", frame)
        complete(task, c, Map.put(pending, ref, {worker, worker_ref}))

      %Phoenix.Socket.Reply{ref: ref, status: status, payload: payload}
      when is_map_key(pending, ref) ->
        {worker, worker_ref} = pending[ref]
        send(worker, {worker_ref, {status, payload}})
        complete(task, c, Map.delete(pending, ref))

      %Phoenix.Socket.Message{event: "api_cancel", payload: %{"request_id" => id}} ->
        :ok = ApiForwarder.cancel(c.forwarder, id)
        send(self(), {:cancelled, id})
        complete(task, c, pending)

      {ref, result} when ref == task.ref ->
        Process.demonitor(ref, [:flush])
        result
    after
      10_000 -> flunk("host API integration call did not finish")
    end
  end
end
