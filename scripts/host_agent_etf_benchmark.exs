# Run with the isolated protocol ebin on the code path. See the accompanying
# docs/testing/host-agent-etf-benchmark.md for commands and measurement limits.
defmodule Backplane.HostAgent.ETFBenchmark do
  @moduledoc false

  alias Backplane.HostProtocol
  import Bitwise

  @guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  @timeout 30_000

  def run do
    unless Code.ensure_loaded?(HostProtocol),
      do: raise("Add backplane_host_protocol/ebin with -pa")

    unless Code.ensure_loaded?(Formata.JSON), do: raise("Add the resolved Formata ebin with -pa")
    {:ok, _apps} = Application.ensure_all_started(:crypto)
    repeats = System.get_env("BENCH_RUNS", "3") |> String.to_integer()
    scale = System.get_env("BENCH_SCALE", "1.0") |> String.to_float()
    true = repeats > 0 and scale > 0
    fixtures = fixtures()

    results =
      for fixture <- fixtures, format <- [:json, :etf] do
        samples = max(3, round(fixture.samples * scale))
        wires = Enum.map(fixture.messages, &encode(format, &1))

        true =
          Enum.zip_with(wires, fixture.messages, fn wire, message ->
            decode(format, wire) == message
          end)
          |> Enum.all?()

        runs =
          for _run <- 1..repeats do
            Enum.each(1..5, fn _ ->
              Enum.each(fixture.messages, &encode(format, &1))
              Enum.each(wires, &decode(format, &1))
            end)

            encoding =
              measure(fn -> Enum.each(fixture.messages, &encode(format, &1)) end, samples)

            decoding = measure(fn -> Enum.each(wires, &decode(format, &1)) end, samples)

            server_encoding =
              measure(
                fn -> Enum.each(fixture.messages, &encode(format, &1, :server)) end,
                samples
              )

            server_decoding =
              measure(fn -> Enum.each(wires, &decode(format, &1, :server)) end, samples)

            network =
              with_loopback(format, 0, fn socket, _server ->
                exchange = fn -> Enum.each(fixture.messages, &exchange(socket, format, &1)) end
                Enum.each(1..5, fn _ -> exchange.() end)
                measure(exchange, samples)
              end)

            network =
              Map.put(
                network,
                :semantic_mib_per_second,
                fixture.semantic_bytes * network.transactions_per_second / 1_048_576
              )

            components =
              if format == :etf, do: components(fixture.messages, wires, samples), else: %{}

            %{
              encode: encoding,
              decode: decoding,
              server_encode: server_encoding,
              server_decode: server_decoding,
              loopback: network,
              components: components
            }
          end

        %{
          fixture: fixture.name,
          format: format,
          frames_per_transaction: length(wires),
          semantic_bytes_per_transaction: fixture.semantic_bytes,
          envelope_bytes: Enum.map(wires, &byte_size/1),
          client_ws_bytes: Enum.sum(Enum.map(wires, &frame_size(&1, true))),
          server_ws_bytes: Enum.sum(Enum.map(wires, &frame_size(&1, false))),
          samples_per_run: samples,
          runs: runs
        }
      end

    slow =
      for format <- [:json, :etf] do
        Task.async(fn -> slow_consumer(format) end) |> Task.await(@timeout)
      end

    IO.puts(
      JSON.encode!(%{
        environment: environment(),
        configuration: %{
          repeats: repeats,
          scale: scale,
          warmup_transactions: 5,
          compression: false,
          concurrent_transactions: 1
        },
        results: results,
        slow_consumer: slow
      })
    )
  end

  defp fixtures do
    chunk = :binary.copy(<<0, 255, 131, 80, 89, 87, 74, 106>>, 6_144)

    text_events =
      for index <- 1..32,
          do: %{"event_id" => "event-#{index}", "text" => String.duplicate("x", 15_872)}

    bundle = :binary.copy(chunk, 5) <> binary_part(chunk, 0, 16_384)
    checksum = :crypto.hash(:sha256, bundle) |> Base.encode16(case: :lower)

    bundle_messages =
      bundle
      |> chunks(48 * 1024)
      |> Enum.with_index()
      |> Enum.map(fn {data, index} ->
        envelope("phx_reply", %{
          "status" => "ok",
          "response" => %{
            "ok" => true,
            "result" => %{
              "protocol" => "skill_bundle.v2",
              "encoding" => "binary",
              "data" => data,
              "index" => index,
              "last" => index == 5,
              "checksum" => checksum
            }
          }
        })
      end)

    [
      fixture(
        "join",
        [
          envelope("phx_join", %{
            "host_id" => "host-benchmark",
            "capabilities" => ["host_api.v2", "skill_bundle.v2"]
          })
        ],
        500
      ),
      fixture(
        "heartbeat",
        [%{envelope("heartbeat", %{}) | topic: "phoenix", join_ref: nil}],
        500
      ),
      fixture(
        "host_status",
        [
          envelope("status", %{
            "online" => true,
            "version" => "fixture",
            "cpu" => 0.25,
            "services" => ["day", "fs"]
          })
        ],
        500
      ),
      fixture(
        "tool_result",
        [
          envelope("tool_result", %{
            "call_id" => "call-1",
            "ok" => true,
            "result" => %{"date" => "2026-12-11", "timezone" => "UTC"}
          })
        ],
        500
      ),
      fixture(
        "diagnostics_batch",
        [envelope("diagnostics_batch", %{"batch_id" => "batch-text", "events" => text_events})],
        50
      ),
      fixture(
        "dense_memory_batch",
        [
          envelope("memory_batch", %{
            "batch_id" => "batch-dense",
            "values" => List.duplicate(256, 98_000),
            "text" => String.duplicate("x", 128_000)
          })
        ],
        50
      ),
      fixture("chunk_48k", [api_chunk(chunk, 0)], 200, byte_size(chunk)),
      fixture(
        "api_stream_32_chunks",
        Enum.map(0..31, &api_chunk(chunk, &1)),
        20,
        32 * byte_size(chunk)
      ),
      fixture("bundle_256k", bundle_messages, 20, byte_size(bundle))
    ]
  end

  defp fixture(name, messages, samples, semantic_bytes \\ nil) do
    %{
      name: name,
      messages: messages,
      samples: samples,
      semantic_bytes:
        semantic_bytes || Enum.sum(Enum.map(messages, &byte_size(JSON.encode!(&1.payload))))
    }
  end

  defp envelope(event, payload) do
    %{
      join_ref: "join-1",
      ref: "request-1",
      topic: "host_agent:host-benchmark",
      event: event,
      payload: payload
    }
  end

  defp api_chunk(data, sequence) do
    envelope("api_response", %{
      "protocol" => "host_api.v2",
      "request_id" => "request-benchmark",
      "type" => "chunk",
      "sequence" => sequence,
      "data" => data
    })
  end

  defp chunks(<<>>, _size), do: []
  defp chunks(bytes, size) when byte_size(bytes) <= size, do: [bytes]

  defp chunks(bytes, size) do
    <<head::binary-size(size), tail::binary>> = bytes
    [head | chunks(tail, size)]
  end

  defp encode(format, message, side \\ :client)

  defp encode(:etf, message, _side) do
    {:ok, bytes} = HostProtocol.encode(message)
    bytes
  end

  defp encode(:json, message, side) do
    message = json_projection(message)
    library = json_library(side)

    library.encode!([
      message.join_ref,
      message.ref,
      message.topic,
      message.event,
      message.payload
    ])
  end

  defp decode(format, bytes, side \\ :client)

  defp decode(:etf, bytes, _side) do
    {:ok, message} = HostProtocol.decode(:binary, bytes)
    message
  end

  defp decode(:json, bytes, side) do
    library = json_library(side)
    [join_ref, ref, topic, event, payload] = library.decode!(bytes)
    raw_projection(%{join_ref: join_ref, ref: ref, topic: topic, event: event, payload: payload})
  end

  defp json_library(:client), do: JSON
  defp json_library(:server), do: Formata.JSON

  defp json_projection(
         %{event: "api_response", payload: %{"protocol" => "host_api.v2"} = payload} = message
       ) do
    %{
      message
      | payload: %{
          payload
          | "protocol" => "host_api.v1",
            "data" => Base.encode64(payload["data"])
        }
    }
  end

  defp json_projection(%{event: "phx_reply"} = message) do
    update_in(message.payload["response"]["result"], fn result ->
      %{
        result
        | "protocol" => "skill_bundle.v1",
          "encoding" => "base64",
          "data" => Base.encode64(result["data"])
      }
    end)
  end

  defp json_projection(message), do: message

  defp raw_projection(
         %{event: "api_response", payload: %{"protocol" => "host_api.v1"} = payload} = message
       ) do
    %{
      message
      | payload: %{
          payload
          | "protocol" => "host_api.v2",
            "data" => Base.decode64!(payload["data"])
        }
    }
  end

  defp raw_projection(%{event: "phx_reply"} = message) do
    update_in(message.payload["response"]["result"], fn result ->
      %{
        result
        | "protocol" => "skill_bundle.v2",
          "encoding" => "binary",
          "data" => Base.decode64!(result["data"])
      }
    end)
  end

  defp raw_projection(message), do: message

  defp measure(fun, samples) do
    before = counters()
    started = System.monotonic_time(:nanosecond)

    times =
      for _sample <- 1..samples do
        start = System.monotonic_time(:nanosecond)
        fun.()
        (System.monotonic_time(:nanosecond) - start) / 1_000
      end

    elapsed = System.monotonic_time(:nanosecond) - started
    after_measure = counters()
    sorted = Enum.sort(times)

    %{
      p50_us: percentile(sorted, 0.50),
      p95_us: percentile(sorted, 0.95),
      p99_us: percentile(sorted, 0.99),
      transactions_per_second: samples * 1_000_000_000 / elapsed,
      elapsed_us: elapsed / 1_000,
      gc_collections: after_measure.gc - before.gc,
      gc_words_reclaimed: after_measure.words - before.words,
      reductions: after_measure.reductions - before.reductions,
      vm_memory_before: before.memory,
      vm_memory_after: after_measure.memory
    }
  end

  defp components(messages, wires, samples) do
    terms =
      Enum.map(messages, fn message ->
        {"bph", 1, message.join_ref, message.ref, message.topic, message.event, message.payload}
      end)

    %{
      payload_validation:
        measure(
          fn ->
            Enum.each(messages, fn message ->
              :ok = Backplane.HostProtocol.Validation.envelope(message)
            end)
          end,
          samples
        ),
      external_size:
        measure(fn -> Enum.each(terms, &:erlang.external_size(&1, minor_version: 2)) end, samples),
      term_to_binary:
        measure(
          fn -> Enum.each(terms, &:erlang.term_to_binary(&1, minor_version: 2)) end,
          samples
        ),
      safe_binary_to_term:
        measure(fn -> Enum.each(wires, &:erlang.binary_to_term(&1, [:safe, :used])) end, samples)
    }
  end

  defp counters do
    {gc, words, _} = :erlang.statistics(:garbage_collection)
    {reductions, _} = :erlang.statistics(:reductions)
    %{gc: gc, words: words, reductions: reductions, memory: :erlang.memory(:total)}
  end

  defp percentile(sorted, probability),
    do: Enum.at(sorted, max(0, ceil(length(sorted) * probability) - 1))

  defp exchange(socket, format, message) do
    opcode = opcode(format)
    payload = encode(format, message)
    :ok = :gen_tcp.send(socket, frame(opcode, payload, true))
    {^opcode, response} = read_frame(socket, false)
    ^message = decode(format, response)
    :ok
  end

  defp with_loopback(format, delay_ms, fun) do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        ip: {127, 0, 0, 1},
        nodelay: true,
        reuseaddr: true
      ])

    {:ok, port} = :inet.port(listener)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, @timeout)

        try do
          server_handshake(socket)
          serve(socket, format, delay_ms)
        after
          :gen_tcp.close(socket)
        end
      end)

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, nodelay: true], @timeout)

    try do
      client_handshake(socket, port)
      fun.(socket, server.pid)
    after
      :gen_tcp.close(socket)
      :gen_tcp.close(listener)
      Task.await(server, @timeout)
    end
  end

  defp serve(socket, format, delay_ms) do
    {received_opcode, payload} = read_frame(socket, true)
    true = received_opcode == opcode(format)
    message = decode(format, payload, :server)
    if delay_ms > 0, do: Process.sleep(delay_ms)
    :ok = :gen_tcp.send(socket, frame(received_opcode, encode(format, message, :server), false))
    serve(socket, format, delay_ms)
  catch
    :throw, :socket_closed -> :ok
  end

  defp client_handshake(socket, port) do
    key = :crypto.strong_rand_bytes(16) |> Base.encode64()

    :ok =
      :gen_tcp.send(socket, [
        "GET /benchmark HTTP/1.1\r\nHost: 127.0.0.1:",
        Integer.to_string(port),
        "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ",
        key,
        "\r\nSec-WebSocket-Version: 13\r\n\r\n"
      ])

    headers = read_headers(socket)
    true = String.starts_with?(headers, "HTTP/1.1 101 ")
    true = String.contains?(headers, "Sec-WebSocket-Accept: #{accept_key(key)}\r\n")
  end

  defp server_handshake(socket) do
    request = read_headers(socket)
    [_, key] = Regex.run(~r/Sec-WebSocket-Key: ([^\r]+)\r\n/, request)

    :ok =
      :gen_tcp.send(socket, [
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ",
        accept_key(key),
        "\r\n\r\n"
      ])
  end

  defp accept_key(key), do: :crypto.hash(:sha, key <> @guid) |> Base.encode64()

  defp read_headers(socket, bytes \\ "") do
    if String.ends_with?(bytes, "\r\n\r\n"),
      do: bytes,
      else: read_headers(socket, bytes <> read_exact(socket, 1))
  end

  defp frame(opcode, payload, masked?) do
    size = byte_size(payload)
    mask_bit = if masked?, do: 128, else: 0

    length =
      cond do
        size < 126 -> <<bor(mask_bit, size)>>
        size <= 65_535 -> <<bor(mask_bit, 126), size::16>>
        true -> <<bor(mask_bit, 127), size::64>>
      end

    if masked? do
      key = :crypto.strong_rand_bytes(4)
      [<<bor(128, opcode)>>, length, key, mask(payload, key)]
    else
      [<<bor(128, opcode)>>, length, payload]
    end
  end

  defp read_frame(socket, masked?) do
    <<1::1, 0::3, opcode::4, mask_bit::1, length::7>> = read_exact(socket, 2)
    true = mask_bit == 1 == masked?

    size =
      case length do
        126 ->
          <<size::16>> = read_exact(socket, 2)
          size

        127 ->
          <<size::64>> = read_exact(socket, 8)
          size

        size ->
          size
      end

    true = size <= 640 * 1024
    key = if masked?, do: read_exact(socket, 4), else: nil
    payload = read_exact(socket, size)
    {opcode, if(masked?, do: mask(payload, key), else: payload)}
  end

  defp read_exact(_socket, 0), do: <<>>

  defp read_exact(socket, size) do
    case :gen_tcp.recv(socket, size, @timeout) do
      {:ok, bytes} -> bytes
      {:error, :closed} -> throw(:socket_closed)
      {:error, reason} -> raise("WebSocket receive failed #{inspect(reason)}")
    end
  end

  defp mask(bytes, key) do
    repeated = :binary.copy(key, div(byte_size(bytes), 4) + 1)
    :crypto.exor(bytes, binary_part(repeated, 0, byte_size(bytes)))
  end

  defp frame_size(payload, masked?) do
    size = byte_size(payload)

    header =
      cond do
        size < 126 -> 2
        size <= 65_535 -> 4
        true -> 10
      end

    size + header + if(masked?, do: 4, else: 0)
  end

  defp opcode(:json), do: 1
  defp opcode(:etf), do: 2

  defp slow_consumer(format) do
    message = api_chunk(:binary.copy(<<0, 255, 131, 80>>, 12_288), 0)

    with_loopback(format, 2, fn socket, server ->
      owner = self()

      monitor =
        Task.async(fn ->
          observe(owner, server, %{
            mailbox: 0,
            memory: 0,
            binary_bytes: 0,
            server_mailbox: 0,
            server_memory: 0,
            server_binary_bytes: 0
          })
        end)

      started = System.monotonic_time(:microsecond)

      last_send =
        Enum.reduce(1..64, started, fn _, _ ->
          sent = System.monotonic_time(:microsecond)
          exchange(socket, format, message)
          sent
        end)

      finished = System.monotonic_time(:microsecond)
      send(monitor.pid, :stop)
      observed = Task.await(monitor)
      :erlang.garbage_collect(owner)
      :erlang.garbage_collect(server)

      Map.merge(observed, %{
        format: format,
        frames: 64,
        raw_bytes: 64 * 48 * 1024,
        consumer_delay_ms: 2,
        max_in_flight: 1,
        elapsed_us: finished - started,
        final_frame_drain_us: finished - last_send,
        producer_mailbox_after_drain: process_stat(owner, :message_queue_len),
        consumer_mailbox_after_drain: process_stat(server, :message_queue_len),
        producer_memory_after_gc: process_stat(owner, :memory),
        consumer_memory_after_gc: process_stat(server, :memory),
        producer_binary_bytes_after_gc: binary_bytes(owner),
        consumer_binary_bytes_after_gc: binary_bytes(server)
      })
    end)
  end

  defp observe(producer, consumer, maxima) do
    receive do
      :stop -> maxima
    after
      1 ->
        observe(producer, consumer, %{
          mailbox: max(maxima.mailbox, process_stat(producer, :message_queue_len)),
          memory: max(maxima.memory, process_stat(producer, :memory)),
          binary_bytes: max(maxima.binary_bytes, binary_bytes(producer)),
          server_mailbox: max(maxima.server_mailbox, process_stat(consumer, :message_queue_len)),
          server_memory: max(maxima.server_memory, process_stat(consumer, :memory)),
          server_binary_bytes: max(maxima.server_binary_bytes, binary_bytes(consumer))
        })
    end
  end

  defp binary_bytes(pid) do
    {:binary, binaries} = Process.info(pid, :binary)
    Enum.sum(Enum.map(binaries, fn {_ref, bytes, _references} -> bytes end))
  end

  defp process_stat(pid, key), do: pid |> Process.info(key) |> elem(1)

  defp environment do
    cpu =
      File.read!("/proc/cpuinfo") |> then(&Regex.run(~r/model name\s+: (.+)/, &1)) |> List.last()

    %{
      timestamp_utc: DateTime.utc_now() |> DateTime.to_iso8601(),
      cpu: cpu,
      schedulers: :erlang.system_info(:schedulers_online),
      word_bytes: :erlang.system_info(:wordsize),
      elixir: System.version(),
      otp: List.to_string(:erlang.system_info(:otp_release)),
      erts: List.to_string(:erlang.system_info(:version)),
      architecture: List.to_string(:erlang.system_info(:system_architecture)),
      json_client: "Elixir.JSON",
      json_server: "Formata.JSON",
      protocol_module_md5: Base.encode16(HostProtocol.module_info(:md5), case: :lower),
      validation_module_md5:
        Base.encode16(Backplane.HostProtocol.Validation.module_info(:md5), case: :lower),
      limits_module_md5:
        Base.encode16(Backplane.HostProtocol.Limits.module_info(:md5), case: :lower),
      decoder_module_md5:
        Base.encode16(Backplane.HostProtocol.BoundedDecoder.module_info(:md5), case: :lower)
    }
  end
end

Backplane.HostAgent.ETFBenchmark.run()
