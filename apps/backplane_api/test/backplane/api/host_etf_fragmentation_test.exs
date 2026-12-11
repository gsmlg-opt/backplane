defmodule Backplane.Api.HostEtfFragmentationTest do
  use ExUnit.Case, async: false
  import Bitwise

  @fragment_bytes 4096

  defmodule Socket do
    def init(owner), do: {:ok, owner}

    def handle_in({bytes, [opcode: :binary]}, owner) do
      send(owner, {:delivered, byte_size(bytes)})
      {:ok, owner}
    end

    def handle_info(_, owner), do: {:ok, owner}
  end

  defmodule Upgrade do
    def init(opts), do: opts

    def call(conn, {owner, options}),
      do: WebSockAdapter.upgrade(conn, Socket, owner, options)
  end

  setup do
    {_, _, opts} =
      Enum.find(Backplane.Api.Endpoint.__sockets__(), fn {path, _, _} ->
        path == "/host-agent/socket"
      end)

    options = Keyword.take(opts[:websocket], [:max_frame_size, :max_message_size, :max_fragments])
    assert options[:max_frame_size] == 640 * 1024
    %{limit: options[:max_frame_size], options: options}
  end

  test "Gaoxy admits exactly the host message limit and closes oversized messages with 1009", c do
    server =
      start_supervised!(
        {Gaoxy.HTTP, plug: {Upgrade, {self(), c.options}}, ip: {127, 0, 0, 1}, port: 0}
      )

    %{local: {:ok, {_, port}}} = Gaoxy.info(server, :http)
    limit = c.limit

    for scenario <- [:exact, :fragmented_over, :single_over] do
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

      try do
        :ok =
          :gen_tcp.send(
            socket,
            "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
          )

        assert "HTTP/1.1 101" <> _ = read_headers(socket)
        :ok = :gen_tcp.send(socket, fixture(scenario, limit, 1))

        if scenario == :exact do
          assert_receive {:delivered, ^limit}, 5_000
        else
          assert {:ok, <<136, _len, 1009::16>>} = :gen_tcp.recv(socket, 4, 5_000)
          refute_received {:delivered, _}
        end
      after
        :gen_tcp.close(socket)
      end
    end
  end

  test "the client admits exactly the host message limit and rejects both forms of overflow", c do
    limit = c.limit

    for scenario <- [:exact, :fragmented_over, :single_over] do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])

      try do
        {:ok, {_ip, port}} = :inet.sockname(listener)
        peer = Task.async(fn -> send_fixture(listener, scenario, limit) end)

        socket =
          HTTP.WebSocket.new("ws://127.0.0.1:#{port}", [],
            max_message_size: limit,
            binary_type: :array_buffer
          )

        assert_receive {HTTP.WebSocket, ^socket, %HTTP.WebSocket.Event.Open{}}, 5_000

        if scenario == :exact do
          assert_receive {HTTP.WebSocket, ^socket,
                          %HTTP.WebSocket.Event.Message{data: %{data: bytes}}},
                         5_000

          assert byte_size(bytes) == limit
          send(peer.pid, :done)
        end

        assert :ok = Task.await(peer, 5_000)
      after
        :gen_tcp.close(listener)
      end
    end
  end

  defp send_fixture(listener, scenario, limit) do
    {:ok, socket} = :gen_tcp.accept(listener, 5_000)

    try do
      [_, key] = Regex.run(~r/sec-websocket-key: ([^\r]+)/i, read_headers(socket))

      accept =
        :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11") |> Base.encode64()

      :ok =
        :gen_tcp.send(socket, [
          "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ",
          accept,
          "\r\n\r\n"
        ])

      :ok = :gen_tcp.send(socket, fixture(scenario, limit, 0))

      if scenario == :exact do
        assert_receive :done, 5_000
      else
        assert {:ok, <<136, 1::1, _len::7, mask::32, prefix::16>>} =
                 :gen_tcp.recv(socket, 8, 5_000)

        assert bxor(prefix, bsr(mask, 16)) == 1009
      end

      :ok
    after
      :gen_tcp.close(socket)
    end
  end

  defp read_headers(socket, acc \\ "") do
    if String.ends_with?(acc, "\r\n\r\n") do
      acc
    else
      {:ok, bytes} = :gen_tcp.recv(socket, 1, 5_000)
      read_headers(socket, acc <> bytes)
    end
  end

  defp fixture(:single_over, limit, mask), do: frame(1, 2, limit + 1, mask)

  defp fixture(scenario, limit, mask) do
    count = div(limit, @fragment_bytes)
    rest = rem(limit, @fragment_bytes)
    last_bytes = @fragment_bytes + rest + if(scenario == :fragmented_over, do: 1, else: 0)

    [
      frame(0, 2, @fragment_bytes, mask),
      List.duplicate(frame(0, 0, @fragment_bytes, mask), count - 2),
      frame(1, 0, last_bytes, mask)
    ]
  end

  defp frame(fin, opcode, len, mask) do
    header =
      if len < 65_536,
        do: <<fin::1, 0::3, opcode::4, mask::1, 126::7, len::16>>,
        else: <<fin::1, 0::3, opcode::4, mask::1, 127::7, len::64>>

    [header, if(mask == 1, do: <<0::32>>, else: ""), :binary.copy(<<0>>, len)]
  end
end
