defmodule Backplane.HostApi.TransportTest do
  use ExUnit.Case, async: true

  alias Backplane.HostApi.Transport

  setup do
    server = start_supervised!({Transport, name: {:global, {__MODULE__, make_ref()}}})
    owner = self()
    channel = spawn(fn -> channel_loop(owner) end)
    on_exit(fn -> Process.exit(channel, :kill) end)
    :ok = Transport.connect("host", channel, server)
    :ok = Transport.ready("host", channel, %{"service" => 1}, server)
    %{server: server, channel: channel}
  end

  test "acknowledges chunks only after consumer processing and enforces sequence", c do
    assert {:ok, id} = open(c)
    assert_receive {:channel, _, {:host_api_request, ^id, %{"service_revision" => 1}}}

    assert :ok =
             deliver(c, id, %{"type" => "headers", "status" => 200, "headers" => []}, :headers)

    assert_receive {:host_api_frame, ^id, {:headers, 200, []}}
    refute_receive {:channel, _, {:host_api_ack, :headers, :ok}}, 10

    assert {:error, :invalid_response} = deliver(c, id, chunk(0, "early"), :early)
    assert :ok = Transport.ack(id, c.server)
    assert_receive {:channel, _, {:host_api_ack, :headers, :ok}}
    assert :ok = deliver(c, id, chunk(0, "data: hello\n\n"), :chunk)
    assert_receive {:host_api_frame, ^id, {:chunk, "data: hello\n\n"}}
    assert :ok = Transport.ack(id, c.server)
    assert {:error, :invalid_response} = deliver(c, id, chunk(0, "duplicate"), :duplicate)
    assert :ok = deliver(c, id, %{"type" => "done"}, :done)
    assert_receive {:host_api_frame, ^id, :done}
    assert :ok = Transport.ack(id, c.server)
    assert {:error, :invalid_response} = deliver(c, id, chunk(1, "late"), :late)
  end

  test "only Responses and Messages can request up to an hour", c do
    for api <- ~w(openai_responses anthropic_messages) do
      request = Map.put(payload(), "api", api)

      assert {:ok, id} =
               Transport.open("host", "service", 1, request, server: c.server, timeout: 3_600_000)

      assert_receive {:channel, _, {:host_api_request, ^id, %{"timeout_ms" => 3_600_000}}}

      assert {:error, :invalid_request} =
               Transport.open("host", "service", 1, request, server: c.server, timeout: 3_600_001)
    end

    assert {:error, :invalid_request} =
             Transport.open("host", "service", 1, payload(), server: c.server, timeout: 300_001)
  end

  test "v2 binds raw bytes, response version, backpressure and ownership to this connection", c do
    :ok = Transport.connect("host", c.channel, "host_api.v2", c.server)
    :ok = Transport.ready("host", c.channel, %{"service" => 1}, c.server)
    request = Map.drop(payload(), ["body_base64"])

    assert {:error, :invalid_request} =
             Transport.open(
               "host",
               "service",
               1,
               Map.put(request, "body", :binary.copy("x", 384 * 1024 + 1)),
               server: c.server
             )

    body = :binary.copy(<<0, 255, 131, 80>>, div(384 * 1024, 4))

    assert {:ok, id} =
             Transport.open("host", "service", 1, Map.put(request, "body", body),
               server: c.server
             )

    assert_receive {:channel, _,
                    {:host_api_request, ^id,
                     %{"protocol" => "host_api.v2", "body" => ^body} = wire}}

    refute Map.has_key?(wire, "body_base64")
    headers = %{"type" => "headers", "status" => 200, "headers" => []}
    assert {:error, :invalid_response} = deliver(c, id, headers, :old_version)
    assert :ok = deliver(c, id, Map.put(headers, "protocol", "host_api.v2"), :h)
    assert_receive {:host_api_frame, ^id, {:headers, 200, []}}
    bytes = :binary.copy("dGVz", div(48 * 1024, 4))
    chunk = %{"protocol" => "host_api.v2", "type" => "chunk", "data" => bytes, "sequence" => 0}
    assert {:error, :invalid_response} = deliver(c, id, chunk, :early)
    assert :ok = Transport.ack(id, c.server)

    assert {:error, :invalid_response} =
             deliver(c, id, %{chunk | "data" => bytes <> "!"}, :oversize)

    assert :ok = deliver(c, id, chunk, :data)
    assert_receive {:host_api_frame, ^id, {:chunk, ^bytes}}
    assert :ok = Transport.ack(id, c.server)
    assert {:error, :not_found} = Transport.ack(id, c.server)
    assert {:error, :invalid_response} = deliver(c, id, chunk, :duplicate)
    assert :ok = Transport.cancel(id, c.server)
    assert_receive {:channel, _, {:host_api_cancel, ^id}}
    assert {:error, :invalid_response} = deliver(c, id, chunk, :late)
  end

  test "v2 admits eight pending requests and exactly 50,000,000 raw response bytes", c do
    :ok = Transport.connect("host", c.channel, "host_api.v2", c.server)
    :ok = Transport.ready("host", c.channel, %{"service" => 1}, c.server)

    [id | others] =
      for _ <- 1..8 do
        {:ok, id} = open(c)
        id
      end

    assert {:error, :service_unavailable} = open(c)
    for other <- others, do: assert(:ok == Transport.cancel(other, c.server))

    headers = %{
      "protocol" => "host_api.v2",
      "type" => "headers",
      "status" => 200,
      "headers" => []
    }

    :ok = deliver(c, id, headers, :headers)
    assert_receive {:host_api_frame, ^id, {:headers, 200, []}}
    :ok = Transport.ack(id, c.server)

    full = :binary.copy(<<255>>, 48 * 1024)
    count = div(50_000_000, byte_size(full))

    for seq <- 0..count do
      data =
        if seq < count, do: full, else: binary_part(full, 0, rem(50_000_000, byte_size(full)))

      assert :ok =
               deliver(
                 c,
                 id,
                 %{
                   "protocol" => "host_api.v2",
                   "type" => "chunk",
                   "sequence" => seq,
                   "data" => data
                 },
                 seq
               )

      assert_receive {:host_api_frame, ^id, {:chunk, ^data}}
      :ok = Transport.ack(id, c.server)
      assert_receive {:channel, _, {:host_api_ack, ^seq, :ok}}
    end

    assert {:error, :invalid_response} =
             deliver(
               c,
               id,
               %{
                 "protocol" => "host_api.v2",
                 "type" => "chunk",
                 "sequence" => count + 1,
                 "data" => <<0>>
               },
               :over
             )

    assert :ok = Transport.cancel(id, c.server)
  end

  test "v2 lost ACK expires the frame and late ACK cannot advance replacement requests", c do
    :ok = Transport.connect("host", c.channel, "host_api.v2", c.server)
    :ok = Transport.ready("host", c.channel, %{"service" => 1}, c.server)
    {:ok, id} = Transport.open("host", "service", 1, payload(), server: c.server, timeout: 100)

    headers = %{
      "protocol" => "host_api.v2",
      "type" => "headers",
      "status" => 200,
      "headers" => []
    }

    assert :ok = deliver(c, id, headers, :lost)
    assert_receive {:host_api_frame, ^id, {:headers, 200, []}}
    assert_receive {:host_api_error, ^id, :timeout}, 1_000
    assert_receive {:channel, _, {:host_api_ack, :lost, {:error, :cancelled}}}
    assert_receive {:channel, _, {:host_api_cancel, ^id}}

    owner = self()
    replacement = spawn(fn -> channel_loop(owner) end)
    on_exit(fn -> Process.exit(replacement, :kill) end)
    :ok = Transport.connect("host", replacement, "host_api.v2", c.server)
    :ok = Transport.ready("host", replacement, %{"service" => 1}, c.server)
    {:ok, new_id} = open(c)
    assert {:error, :invalid_response} = deliver(c, new_id, headers, :old_channel)
    assert :ok = deliver(%{c | channel: replacement}, new_id, headers, :new_headers)
    assert {:error, :not_found} = Transport.ack(id, c.server)
    refute_receive {:channel, ^replacement, {:host_api_ack, :new_headers, :ok}}, 20
    assert :ok = Transport.ack(new_id, c.server)
    assert_receive {:channel, ^replacement, {:host_api_ack, :new_headers, :ok}}
    Process.exit(replacement, :kill)
    assert_receive {:host_api_error, ^new_id, :not_connected}
  end

  test "replacement cancels old requests and stale DOWN cannot retire the new connection", c do
    {:ok, id} = open(c)
    owner = self()
    replacement = spawn(fn -> channel_loop(owner) end)
    on_exit(fn -> Process.exit(replacement, :kill) end)
    assert :ok = Transport.connect("host", replacement, c.server)
    assert_receive {:host_api_error, ^id, :not_connected}
    assert_receive {:channel, _, {:host_api_cancel, ^id}}
    assert :ok = Transport.ready("host", replacement, %{"service" => 2}, c.server)
    Process.exit(c.channel, :kill)
    c = %{c | channel: replacement}
    assert {:ok, new_id} = open(c, 2)
    assert_receive {:channel, ^replacement, {:host_api_request, ^new_id, _}}

    assert {:error, :invalid_response} =
             Transport.deliver(
               "host",
               self(),
               %{"request_id" => new_id, "type" => "error", "code" => "upstream_error"},
               :wrong,
               c.server
             )

    assert :ok = Transport.cancel(new_id, c.server)
  end

  test "an incapable replacement retires the previous connection and its pending ACK", c do
    {:ok, id} = open(c)

    assert :ok =
             deliver(c, id, %{"type" => "headers", "status" => 200, "headers" => []}, :headers)

    assert_receive {:host_api_frame, ^id, {:headers, 200, []}}
    assert :ok = Transport.connect("host", self(), nil, c.server)
    assert_receive {:channel, _, {:host_api_ack, :headers, {:error, :cancelled}}}
    assert_receive {:host_api_error, ^id, :not_connected}
    assert {:error, :not_found} = Transport.ack(id, c.server)
    assert {:error, :not_connected} = open(c)
  end

  test "consumer death cancels the remote HTTP operation", c do
    owner = self()

    caller =
      spawn(fn ->
        {:ok, id} = open(c)
        send(owner, {:opened, id})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:opened, id}
    Process.exit(caller, :kill)
    assert_receive {:channel, _, {:host_api_cancel, ^id}}
  end

  test "a stalled request times out and cancels without replay", c do
    assert {:ok, id} =
             Transport.open("host", "service", 1, payload(), server: c.server, timeout: 20)

    assert_receive {:channel, _, {:host_api_request, ^id, _}}
    assert_receive {:host_api_error, ^id, :timeout}
    assert_receive {:channel, _, {:host_api_cancel, ^id}}
    refute_receive {:channel, _, {:host_api_request, ^id, _}}, 30
  end

  test "unregistered revisions and oversized requests never reach a host", c do
    assert {:error, :service_unavailable} = open(c, 2)

    assert {:error, :service_unavailable} =
             Transport.open("host", "missing", nil, payload(), server: c.server)

    oversized =
      Map.put(payload(), "body_base64", Base.encode64(:binary.copy("x", 384 * 1024 + 1)))

    assert {:error, :invalid_request} =
             Transport.open("host", "service", 1, oversized, server: c.server)

    refute_receive {:channel, _, {:host_api_request, _, _}}, 10
  end

  test "large responses cross the channel in bounded acknowledged chunks", c do
    {:ok, id} = open(c)
    :ok = deliver(c, id, %{"type" => "headers", "status" => 200, "headers" => []}, :header)
    assert_receive {:host_api_frame, ^id, {:headers, 200, []}}
    :ok = Transport.ack(id, c.server)
    data = :binary.copy("x", 48 * 1024)

    for sequence <- 0..19 do
      assert :ok = deliver(c, id, chunk(sequence, data), sequence)
      assert_receive {:host_api_frame, ^id, {:chunk, ^data}}
      assert :ok = Transport.ack(id, c.server)
    end

    assert :ok = Transport.cancel(id, c.server)
  end

  test "service replacement fails pending work and clears readiness", c do
    {:ok, id} = open(c)
    assert :ok = Transport.invalidate("host", c.channel, c.server)
    assert_receive {:host_api_error, ^id, :service_unavailable}
    assert {:error, :service_unavailable} = open(c)
  end

  test "rejects malformed response headers before handing them to Plug", c do
    {:ok, id} = open(c)

    assert {:error, :invalid_response} =
             deliver(
               c,
               id,
               %{
                 "type" => "headers",
                 "status" => 200,
                 "headers" => [["invalid header", "value"]]
               },
               :bad
             )

    refute_receive {:host_api_frame, ^id, _}, 10
    assert :ok = Transport.cancel(id, c.server)
  end

  defp open(c, revision \\ 1),
    do: Transport.open("host", "service", revision, payload(), server: c.server)

  defp payload,
    do: %{"api" => "openai_embeddings", "headers" => [], "body_base64" => Base.encode64("{}")}

  defp deliver(c, id, frame, ref),
    do: Transport.deliver("host", c.channel, Map.put(frame, "request_id", id), ref, c.server)

  defp chunk(sequence, data),
    do: %{"type" => "chunk", "sequence" => sequence, "data" => Base.encode64(data)}

  defp channel_loop(owner) do
    receive do
      message ->
        send(owner, {:channel, self(), message})
        channel_loop(owner)
    end
  end
end
