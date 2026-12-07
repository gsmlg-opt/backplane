defmodule Backplane.Api.LiveSessionEndpointTest do
  use Backplane.Api.DataCase, async: false

  alias Backplane.{Clients, Settings}
  alias Backplane.LLM.{Provider, ProviderApi}
  alias Backplane.LLM.OpenAI.Service
  alias HTTP.{ClientCompletion, WebSocket}
  alias HTTP.WebSocket.Event

  defmodule Upstream do
    import Plug.Conn

    def init(owner), do: owner

    def answer,
      do:
        ~S({ "session":{"id":"live_1"}, "transport":{"type":"webrtc","sdp":"v=0\r\na=recvonly\r\n"} })

    def call(%{method: "POST", request_path: "/v1/live/sessions"} = conn, owner) do
      {:ok, body, conn} = read_body(conn)
      send(owner, {:upstream_offer, conn.req_headers, body})
      conn |> put_resp_content_type("application/json") |> send_resp(201, answer())
    end

    def call(conn, owner) do
      send(owner, {:handshake, conn.request_path, conn.query_string, conn.req_headers})
      Relayixir.Proxy.WebSocket.Adapter.upgrade(conn, __MODULE__.Peer, owner)
    end

    defmodule Peer do
      @behaviour WebSock

      @impl true
      def init(owner), do: {:ok, owner}

      @impl true
      def handle_in({bytes, opcode: :text}, owner) do
        send(owner, {:upstream_input, self(), bytes})
        {:ok, owner}
      end

      @impl true
      def handle_info({:output, bytes}, owner), do: {:push, {:text, bytes}, owner}

      @impl true
      def terminate(_reason, owner), do: send(owner, {:upstream_closed, self()})
    end
  end

  setup do
    {:ok, client, token} = Clients.issue_client(%{name: "live-client", scopes: ["llm::invoke"]})

    {:ok, _, models_token} =
      Clients.issue_client(%{name: "models-client", scopes: ["llm::models"]})

    upstream =
      start_supervised!({Gaoxy.HTTP, plug: {Upstream, self()}, port: 0}, id: :live_upstream)

    endpoint =
      start_supervised!({Gaoxy.HTTP, plug: {Backplane.Api.Endpoint, []}, port: 0},
        id: :live_endpoint
      )

    %{local: {:ok, {_, upstream_port}}} = Gaoxy.info(upstream, :http)
    %{local: {:ok, {_, port}}} = Gaoxy.info(endpoint, :http)

    {:ok, _} = Settings.Credentials.store("live-key", "sk-loopback-live", "llm")
    {:ok, provider} = Provider.create(%{name: "voice", credential: "live-key"})

    {:ok, _} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "http://127.0.0.1:#{upstream_port}/v1"
      })

    {:ok, service} =
      Service.create(%{provider_id: provider.id, kind: :live, models: ["gpt-live-1.1"]})

    on_exit(fn ->
      Settings.Credentials.Vault.remove("live-key")
      Settings.Credentials.invalidate_token("live-key")
    end)

    %{
      url: "ws://127.0.0.1:#{port}/v1/live/sessions",
      token: token,
      client: client,
      service: service,
      models_token: models_token
    }
  end

  test "WebRTC offer with Content-Length returns the native JSON answer through the public listener",
       ctx do
    offer = %{
      "transport" => %{"type" => "webrtc", "sdp" => "v=0\r\na=sendrecv\r\n"},
      "session" => %{"model" => "voice/gpt-live-1.1"}
    }

    body = Formata.JSON.encode!(offer)

    headers = [
      {"content-type", "application/json"},
      {"content-length", Integer.to_string(byte_size(body))} | bearer(ctx.token)
    ]

    response =
      ctx.url
      |> URI.parse()
      |> Map.put(:scheme, "http")
      |> HTTP.fetch(method: "POST", headers: headers, body: body)
      |> HTTP.Promise.await()

    assert %HTTP.Response{status: 201} = response
    assert HTTP.Headers.get(response.headers, "content-type") =~ "application/json"
    assert HTTP.Response.text(response) == Upstream.answer()
    assert_receive {:upstream_offer, forwarded_headers, forwarded_body}

    assert Formata.JSON.decode!(forwarded_body) ==
             put_in(offer, ["session", "model"], "gpt-live-1.1")

    assert {"content-type", "application/json"} in forwarded_headers
    assert {"authorization", "Bearer sk-loopback-live"} in forwarded_headers
    refute_received {:upstream_offer, _, _}
  end

  test "rejects unauthorized upgrades and query-based model selection before contacting OpenAI",
       ctx do
    for {url, headers, expected_status} <- [
          {ctx.url, [], 401},
          {ctx.url, bearer(ctx.models_token), 403},
          {ctx.url <> "?model=gpt-live-1.1", bearer(ctx.token), 400}
        ] do
      socket = connect(url, headers)

      assert_receive {WebSocket, ^socket, %Event.Error{handshake: %{status: ^expected_status}}},
                     5_000

      cleanup(socket)
    end

    refute_received {:handshake, _, _, _}
  end

  test "routes on session.start, preserves native events and delivers final usage before disconnect",
       ctx do
    socket = connect(ctx.url, [{"openai-safety-identifier", "voice-user"} | bearer(ctx.token)])
    assert_receive {WebSocket, ^socket, %Event.Open{}}, 5_000
    refute_received {:handshake, _, _, _}

    start = %{
      "type" => "session.start",
      "event_id" => "start-1",
      "session" => %{
        "model" => "voice/gpt-live-1.1",
        "delegation" => %{"type" => "responses", "responses" => %{"model" => "backend-model"}}
      }
    }

    assert :ok = WebSocket.send(socket, Formata.JSON.encode!(start))
    assert_receive {:handshake, "/v1/live/sessions", "", headers}, 5_000
    assert for({"authorization", value} <- headers, do: value) == ["Bearer sk-loopback-live"]
    assert {"openai-safety-identifier", "voice-user"} in headers
    assert_receive {:upstream_input, peer, raw}, 5_000
    assert Formata.JSON.decode!(raw) == put_in(start, ["session", "model"], "gpt-live-1.1")

    started = ~s({"type":"session.started","session":{"id":"live_session_1"}})
    send(peer, {:output, started})
    assert_receive {WebSocket, ^socket, %Event.Message{data: ^started}}, 5_000

    audio = ~s({ "type": "session.input_audio.append", "audio":"AQID", "extension": [1,null] })
    assert :ok = WebSocket.send(socket, audio)
    assert_receive {:upstream_input, ^peer, ^audio}, 5_000

    output = ~s({ "type":"session.output_audio.delta", "delta":"BAUG", "future":{"text":"雪"} })
    send(peer, {:output, output})
    assert_receive {WebSocket, ^socket, %Event.Message{data: ^output}}, 5_000

    close = ~s({"type":"session.close"})
    assert :ok = WebSocket.send(socket, close)
    assert_receive {:upstream_input, ^peer, ^close}, 5_000

    closed = ~s({"type":"session.closed","usage":{"seconds":16}})
    send(peer, {:output, closed})
    assert_receive {WebSocket, ^socket, %Event.Message{data: ^closed}}, 5_000

    cleanup(socket)
    assert_receive {:upstream_closed, ^peer}, 5_000
    refute_received {:handshake, _, _, _}
  end

  test "malformed starts and unavailable models close the socket before upstream dispatch", ctx do
    for event <- [
          ~s({"type":"session.input_audio.append","audio":"AQID"}),
          ~s({"type":"session.start","session":42}),
          ~s({"type":"session.start","session":{"model":"voice/unknown"}}),
          ~s({"type":"session.start","session":{"model":"gpt-live-1.1","model":"other"}})
        ] do
      socket = connect(ctx.url, bearer(ctx.token))
      assert_receive {WebSocket, ^socket, %Event.Open{}}, 5_000
      assert :ok = WebSocket.send(socket, event)
      assert_receive {WebSocket, ^socket, %Event.Close{code: 1008}}, 5_000
      cleanup(socket)
    end

    refute_received {:handshake, _, _, _}
  end

  test "a client revoked between upgrade and session.start cannot open a provider session", ctx do
    socket = connect(ctx.url, bearer(ctx.token))
    assert_receive {WebSocket, ^socket, %Event.Open{}}, 5_000
    assert {:ok, _} = Clients.revoke_client_token(ctx.client)

    start = ~s({"type":"session.start","session":{"model":"gpt-live-1.1"}})
    assert :ok = WebSocket.send(socket, start)
    assert_receive {WebSocket, ^socket, %Event.Close{code: 1008}}, 5_000
    cleanup(socket)
    refute_received {:handshake, _, _, _}
  end

  test "rejects a second session.start on a pinned connection", ctx do
    start = ~s({"type":"session.start","session":{"model":"gpt-live-1.1"}})
    {socket, peer} = open_session(ctx, start)

    assert :ok = WebSocket.send(socket, start)
    assert_receive {WebSocket, ^socket, %Event.Close{code: 1008}}, 5_000
    assert_receive {:upstream_closed, ^peer}, 5_000
    cleanup(socket)
    refute_received {:upstream_input, _, _}
    refute_received {:handshake, _, _, _}
  end

  test "session.start and audio consume the same cumulative input budget", ctx do
    start = ~s({"type":"session.start","session":{"model":"gpt-live-1.1"}})
    audio = ~s({"type":"session.input_audio.append","audio":"AQID"})

    assert {:ok, _} =
             Service.update(ctx.service, %{realtime_max_input_bytes: byte_size(start <> audio)})

    {socket, peer} = open_session(ctx, start)

    assert :ok = WebSocket.send(socket, audio)
    assert_receive {:upstream_input, ^peer, ^audio}, 5_000
    assert :ok = WebSocket.send(socket, audio)
    assert_receive {WebSocket, ^socket, %Event.Close{code: 1009}}, 5_000
    assert_receive {:upstream_closed, ^peer}, 5_000
    cleanup(socket)
    refute_received {:upstream_input, _, _}
  end

  defp open_session(ctx, start) do
    socket = connect(ctx.url, bearer(ctx.token))
    assert_receive {WebSocket, ^socket, %Event.Open{}}, 5_000
    assert :ok = WebSocket.send(socket, start)
    assert_receive {:handshake, "/v1/live/sessions", "", _}, 5_000
    assert_receive {:upstream_input, peer, ^start}, 5_000
    started = ~s({"type":"session.started","session":{"id":"live_session_1"}})
    send(peer, {:output, started})
    assert_receive {WebSocket, ^socket, %Event.Message{data: ^started}}, 5_000
    {socket, peer}
  end

  defp bearer(token), do: [{"authorization", "Bearer " <> token}]

  defp connect(url, headers),
    do: WebSocket.new(url, [], headers: headers, http_version: :http1, mode: :browser)

  defp cleanup(socket) do
    WebSocket.close(socket)
    ClientCompletion.await(WebSocket.completion(socket), 2_000)
  end
end
