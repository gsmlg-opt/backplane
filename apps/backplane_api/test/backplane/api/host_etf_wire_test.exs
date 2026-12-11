defmodule Backplane.Api.HostETFWireTest do
  use Backplane.Api.DataCase, async: false

  alias Backplane.Api.{Endpoint, HostETFSerializer}
  alias Backplane.HostAgent.ETFCodec
  alias Backplane.HostProtocol
  alias Backplane.HostProtocol.Limits
  alias Backplane.Skills.Hosts
  alias HTTP.WebSocket
  alias HTTP.WebSocket.{ArrayBuffer, Event}
  alias Phoenix.Socket.{Broadcast, Message, Reply}

  setup do
    {:ok, host, _, token} = Hosts.create_agent_with_token(%{"name" => "raw-wire"})
    server = start_supervised!({Gaoxy.HTTP, plug: {Endpoint, []}, ip: {127, 0, 0, 1}, port: 0})
    %{local: {:ok, {_, port}}} = Gaoxy.info(server, :http)

    %{
      host: host,
      token: token,
      url: "ws://127.0.0.1:#{port}/host-agent/socket/websocket?host_id=#{host.id}"
    }
  end

  test "raw binary peer sees exact envelope refs, reply and push representations", c do
    ws = open(c, "3.0.0")
    assert_receive {WebSocket, ^ws, %Event.Open{}}, 2_000
    topic = "host_agent:" <> c.host.id
    join = "opaque-join"

    send_term(
      ws,
      {"bph", 1, join, join, topic, "phx_join", %{"host_api" => %{"protocol" => "host_api.v1"}}}
    )

    assert {"bph", 1, ^join, ^join, ^topic, "phx_reply",
            %{
              "status" => "ok",
              "response" => %{
                "selected" => %{"host_api" => "host_api.v1", "skill_bundle" => "skill_bundle.v1"}
              }
            }} = receive_term(ws)

    assert {"bph", 1, ^join, nil, ^topic, "api_services", %{"protocol" => "host_api.v1"}} =
             receive_term(ws)

    send_term(ws, {"bph", 1, nil, "opaque-heartbeat", "phoenix", "heartbeat", %{}})

    assert {"bph", 1, nil, "opaque-heartbeat", "phoenix", "phx_reply",
            %{"response" => %{}, "status" => "ok"}} = receive_term(ws)

    Endpoint.broadcast!(topic, "notice", %{"value" => 1})
    assert {"bph", 1, nil, nil, ^topic, "notice", %{"value" => 1}} = receive_term(ws)
    send_term(ws, {"bph", 1, join, "bye", topic, "phx_leave", %{}})
    assert {"bph", 1, ^join, "bye", ^topic, "phx_reply", %{"status" => "ok"}} = receive_term(ws)
    assert {"bph", 1, ^join, ^join, ^topic, "phx_close", %{}} = receive_term(ws)
    send_term(ws, {"bph", 1, "j2", "j2", topic, "phx_join", %{}})
    assert {"bph", 1, "j2", "j2", ^topic, "phx_reply", _} = receive_term(ws)
    [{manager, _}] = Registry.lookup(Backplane.Skills.AgentManage.Registry, c.host.id)
    Process.exit(:sys.get_state(manager).channel_pid, :kill)

    assert {"bph", 1, "j2", "j2", ^topic, "phx_error", %{"reason" => "channel_crash"}} =
             receive_term(ws)

    WebSocket.close(ws)
  end

  test "handshake rejects unknown vsn and connected ETF peer cannot switch to text", c do
    bad = open(c, "7.0.0")
    assert_receive {WebSocket, ^bad, %Event.Error{handshake: %{status: status}}}, 2_000
    assert status in [400, 403]
    ws = open(c, "3.0.0")
    assert_receive {WebSocket, ^ws, %Event.Open{}}, 2_000
    assert :ok = WebSocket.send(ws, ~s([null,"1","phoenix","heartbeat",{}]))
    assert_receive {WebSocket, ^ws, %Event.Close{}}, 2_000
    refute_received {WebSocket, ^ws, %Event.Message{}}
  end

  test "a host exceeding the depth boundary closes while an independent authenticated host stays usable",
       c do
    ws = open(c, "3.0.0")
    assert_receive {WebSocket, ^ws, %Event.Open{}}, 2_000
    join_peer(ws, c.host.id, "limited-host")

    event = [:backplane, :host_protocol, :error]
    owner = self()
    handler = {__MODULE__, owner}
    :ok = :telemetry.attach(handler, event, &__MODULE__.error_event/4, owner)
    on_exit(fn -> :telemetry.detach(handler) end)

    nested = Enum.reduce(1..Limits.max_depth(), "ordinary UTF-8 text", fn _, value -> [value] end)
    term = {"bph", 1, nil, "depth-boundary", "phoenix", "heartbeat", %{"nested" => nested}}
    bytes = :erlang.term_to_binary(term, minor_version: 2)
    assert byte_size(bytes) < Limits.max_message_bytes()
    assert :ok = WebSocket.send(ws, WebSocket.array_buffer(bytes))

    assert_receive {^event, %{bytes: size, count: 1},
                    %{operation: :decode, reason: :max_depth, version: 1}},
                   2_000

    assert size == byte_size(bytes)
    assert_receive {WebSocket, ^ws, %Event.Close{}}, 2_000

    {:ok, healthy_host, _, healthy_token} =
      Hosts.create_agent_with_token(%{"name" => "healthy-wire"})

    healthy_url =
      c.url
      |> URI.parse()
      |> Map.put(:query, URI.encode_query(%{"host_id" => healthy_host.id}))
      |> URI.to_string()

    healthy = open(%{url: healthy_url, token: healthy_token}, "3.0.0")
    assert_receive {WebSocket, ^healthy, %Event.Open{}}, 2_000
    join_peer(healthy, healthy_host.id, "healthy-host")
    send_term(healthy, {"bph", 1, nil, "healthy-heartbeat", "phoenix", "heartbeat", %{}})

    assert {"bph", 1, nil, "healthy-heartbeat", "phoenix", "phx_reply",
            %{"status" => "ok", "response" => %{}}} = receive_term(healthy)

    WebSocket.close(healthy)
  end

  test "broadcast and reply adapters match Phoenix metadata and reject with payload-free telemetry" do
    msg = %Broadcast{topic: "host_agent:h", event: "notice", payload: %{"ok" => true}}
    assert {:socket_push, :binary, broadcast} = HostETFSerializer.fastlane!(msg)

    assert {"bph", 1, nil, nil, "host_agent:h", "notice", %{"ok" => true}} =
             :erlang.binary_to_term(broadcast, [:safe])

    assert {:socket_push, :binary, reply} =
             HostETFSerializer.encode!(%Reply{
               topic: "h",
               join_ref: "j",
               ref: "x",
               status: :error,
               payload: %{reason: "denied"}
             })

    assert %Message{
             join_ref: "j",
             ref: "x",
             payload: %{"status" => "error", "response" => %{"reason" => "denied"}}
           } = HostETFSerializer.decode!(reply, opcode: :binary)

    event = [:backplane, :host_protocol, :error]
    owner = self()
    :telemetry.attach({__MODULE__, owner}, event, &__MODULE__.error_event/4, owner)
    on_exit(fn -> :telemetry.detach({__MODULE__, owner}) end)
    bytes = "private fixture"
    assert {:error, :invalid_opcode} = ETFCodec.decode({:text, bytes}, [])

    assert_raise ArgumentError, "host-agent ETF v1 decode rejected: invalid_etf", fn ->
      HostETFSerializer.decode!(bytes, opcode: :binary)
    end

    for reason <- [:invalid_opcode, :invalid_etf] do
      assert_receive {^event, %{bytes: 15, count: 1},
                      %{operation: :decode, reason: ^reason, version: 1} = metadata}

      assert map_size(metadata) == 3
    end
  end

  test "both adapters report exact oversized encode bytes and bounded reason/version metadata" do
    fields = %{
      join_ref: "join",
      ref: "oversized-encode",
      topic: "host_agent:fixture",
      event: "fixture",
      payload: %{"text" => String.duplicate("x", Limits.max_message_bytes())}
    }

    assert {:ok, encoded_bytes} = HostProtocol.wire_size(fields)
    assert encoded_bytes > Limits.max_message_bytes()
    event = [:backplane, :host_protocol, :error]
    owner = self()
    handler = {__MODULE__, owner}
    :ok = :telemetry.attach(handler, event, &__MODULE__.error_event/4, owner)
    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:error, :message_too_large} =
             ETFCodec.encode(struct!(Phoenix.SocketClient.Message, fields), [])

    assert_encode_error_event(event, encoded_bytes)

    assert_raise ArgumentError, "host-agent ETF v1 encode rejected: message_too_large", fn ->
      HostETFSerializer.encode!(struct!(Message, fields))
    end

    assert_encode_error_event(event, encoded_bytes)
    refute_received {^event, _measurements, _metadata}
  end

  def error_event(event, measurements, meta, owner), do: send(owner, {event, measurements, meta})

  defp assert_encode_error_event(event, bytes) do
    assert_receive {^event, %{bytes: ^bytes, count: 1} = measurements,
                    %{operation: :encode, reason: :message_too_large, version: 1} = metadata}

    assert map_size(measurements) == 2
    assert map_size(metadata) == 3
  end

  defp join_peer(ws, host_id, join_ref) do
    topic = "host_agent:" <> host_id

    send_term(
      ws,
      {"bph", 1, join_ref, join_ref, topic, "phx_join",
       %{"host_api" => %{"protocol" => "host_api.v1"}}}
    )

    assert {"bph", 1, ^join_ref, ^join_ref, ^topic, "phx_reply", %{"status" => "ok"}} =
             receive_term(ws)

    assert {"bph", 1, ^join_ref, nil, ^topic, "api_services", %{"protocol" => "host_api.v1"}} =
             receive_term(ws)
  end

  defp open(c, version) do
    WebSocket.new(c.url <> "&vsn=" <> version, [],
      http_version: :http1,
      mode: :browser,
      binary_type: :array_buffer,
      headers: [{"x-backplane-host-token", c.token}]
    )
  end

  defp send_term(ws, term) do
    bytes = :erlang.term_to_binary(term, minor_version: 2)
    assert :ok = WebSocket.send(ws, WebSocket.array_buffer(bytes))
  end

  defp receive_term(ws) do
    assert_receive {WebSocket, ^ws, %Event.Message{data: %ArrayBuffer{data: bytes}}}, 2_000
    {term, used} = :erlang.binary_to_term(bytes, [:safe, :used])
    assert used == byte_size(bytes)
    term
  end
end
