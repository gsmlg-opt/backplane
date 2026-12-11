# From the current MIX_ENV=test checkout with both builds precompiled, run
# mix run --no-start --no-compile --no-deps-check scripts/verify_host_agent_frozen_delivery.exs /path/to/legacy
# The legacy VM writes synthetic capture, diagnostics and ordinary outbox databases. The new receiver uses a rollback-only SQL sandbox.
defmodule HostAgentFrozenDelivery do
  import ExUnit.Assertions
  import Ecto.Query

  alias Backplane.Diagnostics.{Events, Sources}
  alias Backplane.DiagnosticsClient.{Envelope, Receipt}
  alias Backplane.HostAgent.{Channel, Connector, HubProxy, MemoryProxy}
  alias Backplane.HostAgent.Diagnostics.{Spool, Uploader}

  alias Backplane.HostAgent.Memory.{
    CaptureUploader,
    EventEnvelope,
    Local,
    Migrator,
    OutboxSync,
    PrivacyFilter,
    Store
  }

  alias Backplane.HostAgent.Memory.Spool.Turso, as: MemorySpool
  alias Backplane.Memory.Events.Event, as: MemoryEvent
  alias Backplane.Memory.Record
  alias Backplane.Repo
  alias Ecto.Adapters.SQL.Sandbox

  defmodule ObservedChannel do
    def push(channel, event, payload, timeout \\ 5_000) do
      result = Channel.push(channel, event, payload, timeout)
      send(self(), {:sent, event, payload, result})
      # Simulate a lost response *after* the real receiver has durably accepted the batch.
      if Process.get(:lose_receipts), do: {:error, :timeout}, else: result
    end
  end

  defmodule ObservedHub do
    def call_tool(name, payload) do
      result = HubProxy.call_tool(name, payload)
      {format, _} = MemoryProxy.wire_context(MemoryProxy.channel())
      send(__MODULE__, {:remember, format, name, payload, result})
      if format == "json_v2" and match?({:ok, _}, result), do: {:error, :timeout}, else: result
    end

    defdelegate pull_memory(cursor, limit), to: HubProxy
  end

  def legacy_write(dir, host, id) do
    assert Mix.env() == :test
    refute Code.ensure_loaded?(Backplane.HostProtocol)

    assert String.starts_with?(
             to_string(:code.which(MemorySpool)),
             File.cwd!() <> "/_build/test/"
           )

    {:ok, _} = Application.ensure_all_started(:backplane_host_agent)
    {memory, diagnostics} = open_spools(dir)

    {payload, privacy} =
      PrivacyFilter.filter(%{"message" => "frozen É", "nested" => %{"values" => [3, 1, 2]}})

    time = DateTime.utc_now() |> DateTime.to_iso8601()
    source = source(host)

    {:ok, _} =
      MemorySpool.append(memory, %{
        event_id: id,
        schema_version: 1,
        host_id: host,
        agent_id: "frozen-agent",
        integration: "codex",
        session_id: id,
        event_type: "agent.prompt.submitted",
        occurred_at: time,
        captured_at: time,
        idempotency_key: id,
        payload_hash: EventEnvelope.payload_hash(payload),
        privacy: privacy,
        payload: payload
      })

    event = %{
      "schema_version" => 1,
      "event_type" => "exception",
      "event_id" => id,
      "source_id" => source.id,
      "application" => source.application,
      "producer_epoch" => "baseline",
      "source_sequence" => 1,
      "occurred_at" => time,
      "quality" => %{"redaction_policy_version" => 1}
    }

    {:ok, _, digest} = Envelope.seal(event)

    %{"receipts" => [%{"status" => "stored"}]} =
      Spool.ingest(diagnostics, source, "baseline", [Receipt.entry(event, digest)])

    outbox = open_outbox(dir)

    {:ok, _} =
      Local.queue_remember(outbox, %{"content" => "frozen remember É"}, "host-agent:" <> id,
        host_id: host
      )

    [entry] = Local.pending_outbox(outbox, 2)
    IO.puts("OUTBOX #{entry_digest(entry)}")
    GenServer.stop(outbox)
    identity = identity(memory, diagnostics)
    GenServer.stop(memory)
    GenServer.stop(diagnostics)
    IO.puts("FROZEN #{identity}")
  end

  def verify(legacy_dir) do
    assert Mix.env() == :test
    assert Code.ensure_loaded?(Backplane.HostProtocol)
    assert Application.get_env(:backplane_system, Repo)[:pool] == Sandbox

    Application.put_env(:backplane_api, :host_agent_scopes, [
      "host_agent.capture",
      "host_agent.import",
      "host_agent.recall",
      "host_agent.diagnostics.write"
    ])

    {:ok, _} = Application.ensure_all_started(:backplane_system)
    # Wait for the application's asynchronous startup settings read before changing pool mode.
    {:ok, %{}} = Backplane.Settings.fetch_many([])
    Sandbox.mode(Repo, :manual)
    owner = Sandbox.start_owner!(Repo, shared: true)
    dir = Path.join(System.tmp_dir!(), "host-etf-spool-#{Ecto.UUID.generate()}")
    File.mkdir!(dir)

    try do
      {:ok, _} = Application.ensure_all_started(:backplane_api)
      {:ok, _} = Application.ensure_all_started(:backplane_host_agent)

      {:ok, host, _, token} =
        Backplane.Skills.Hosts.create_agent_with_token(%{
          "name" => "frozen-#{Ecto.UUID.generate()}"
        })

      {:ok, _} = Sources.register(host.id, source(host.id))
      id = Ecto.UUID.generate()

      {output, exit_status} =
        System.cmd(
          "mix",
          [
            "run",
            "--no-start",
            "--no-compile",
            "--no-deps-check",
            __ENV__.file,
            "legacy-write",
            dir,
            host.id,
            id
          ],
          cd: legacy_dir,
          stderr_to_stdout: true
        )

      assert exit_status == 0, "legacy spool writer failed"
      [_, fingerprint] = Regex.run(~r/^FROZEN ([a-f0-9]{64})$/m, output)
      {memory, diagnostics} = open_spools(dir)
      assert identity(memory, diagnostics) == fingerprint
      [_, outbox_digest] = Regex.run(~r/^OUTBOX ([a-f0-9]{64})$/m, output)
      outbox = open_outbox(dir)
      [entry] = Local.pending_outbox(outbox, 2)
      assert entry_digest(entry) == outbox_digest
      assert entry["payload"]["request_key"] == "host-agent:" <> id
      true = Process.register(self(), ObservedHub)

      {:ok, sync} =
        OutboxSync.start_link(
          store: outbox,
          name: nil,
          hub_proxy: ObservedHub,
          interval_ms: :infinity
        )

      [envelope] = MemorySpool.next_batch(memory, 1, 524_288)
      {:ok, [row]} = Spool.ready(diagnostics, 1)
      assert envelope["event_id"] == row["event_id"] and row["event_id"] == id

      {:ok, server} =
        Gaoxy.HTTP.start_link(plug: {Backplane.Api.Endpoint, []}, ip: {127, 0, 0, 1}, port: 0)

      %{local: {:ok, {_, port}}} = Gaoxy.info(server, :http)

      config = %{
        host_id: host.id,
        token: token,
        machine_name: "frozen",
        interval_ms: 60_000,
        memory: %{enabled: false},
        socket_url: "ws://127.0.0.1:#{port}/host-agent/socket/websocket?host_id=#{host.id}"
      }

      try do
        for format <- ["json_v2", "etf_v1"] do
          {:ok, connection} = Connector.connect(Map.put(config, :wire_format, format))

          try do
            assert connection.wire_format == format
            lose? = format == "json_v2"
            Process.put(:lose_receipts, lose?)
            context = {format, "host_agent:#{host.id}"}
            :ok = MemoryProxy.set_connection(connection)
            verify_remember(sync, outbox, entry, format, host.id)

            memory_result =
              CaptureUploader.drain_once(
                spool: memory,
                spool_module: MemorySpool,
                channel: connection.channel,
                channel_module: ObservedChannel,
                wire_context: context,
                host_id: host.id
              )

            assert_receive {:sent, "memory_events",
                            %{"events" => [^envelope], "batch_id" => memory_batch},
                            {:ok, memory_reply}}

            assert memory_reply["batch_id"] == memory_batch

            assert [
                     %{
                       "event_id" => ^id,
                       "server_event_id" => server_id,
                       "status" => memory_status
                     }
                   ] = memory_reply["results"]

            assert memory_status == if(lose?, do: "accepted", else: "duplicate")
            persisted = Repo.get!(MemoryEvent, server_id)
            assert persisted.payload_hash == envelope["payload_hash"]
            assert persisted.host_id == host.id
            assert persisted.id == id
            assert persisted.raw_envelope["payload"] == envelope["payload"]
            key = "capture:#{byte_size(host.id)}:#{host.id}:#{id}"
            assert persisted.idempotency_key == key

            assert Repo.aggregate(
                     from(e in MemoryEvent,
                       where: e.host_id == ^host.id and e.idempotency_key == ^key
                     ),
                     :count
                   ) == 1

            _ =
              apply(Uploader, :drain_once, [
                diagnostics,
                ObservedChannel,
                connection.channel,
                {100, 524_288},
                context
              ])

            assert_receive {:sent, "diagnostics_sync",
                            %{"events" => [sent], "batch_id" => diag_batch}, {:ok, diag_reply}}

            assert diag_reply["batch_id"] == diag_batch
            assert [%{"event_id" => ^id, "status" => diag_status}] = diag_reply["receipts"]
            assert diag_status == if(lose?, do: "stored", else: "duplicate")
            assert {:ok, _, canonical, digest} = Receipt.validate_entry(sent)
            assert canonical == row["body"] and digest == row["forward_digest"]
            received = Repo.get_by!(Events.Received, event_id: id, source_id: row["source_id"])
            assert received.forward_digest == digest

            query =
              from(e in Events.Event,
                where: e.source_id == ^row["source_id"] and e.event_id == ^id
              )

            assert Repo.aggregate(query, :count) == 1

            if lose? do
              assert {:error, :timeout} = memory_result

              assert {:ok, %{state: :pending, acknowledged: false}} =
                       MemorySpool.event_status(memory, id)

              assert {:ok, [%{"state" => "pending", "count" => 1}]} = Spool.health(diagnostics)
              wait_until_retryable(memory, diagnostics, fingerprint, 100)
            else
              assert {:ok, %{"acknowledged" => 1}} = memory_result
              assert {:ok, %{acknowledged: true}} = MemorySpool.event_status(memory, id)
              assert {:ok, [%{"state" => "confirmed", "bytes" => 0}]} = Spool.health(diagnostics)
            end

            IO.puts(
              "#{format} capture #{memory_status}, Diagnostics #{diag_status}, remember #{if lose?, do: "stored", else: "deduplicated"}; local #{if lose?, do: "pending", else: "confirmed"}"
            )
          after
            MemoryProxy.set_channel(nil)
            Channel.retire_socket(connection.socket)
          end
        end
      after
        Process.unregister(ObservedHub)
        GenServer.stop(sync)
        GenServer.stop(outbox)
        Supervisor.stop(server)
        GenServer.stop(memory)
        GenServer.stop(diagnostics)
      end

      IO.puts("Capture and Diagnostics spool fingerprint #{fingerprint}")
      IO.puts("Memory outbox entry fingerprint #{outbox_digest}")
    after
      Sandbox.stop_owner(owner)
      File.rm_rf!(dir)
    end
  end

  defp open_outbox(dir) do
    {:ok, store} = Store.start_link(database: Path.join(dir, "outbox.db"), pool_size: 1)
    :ok = Migrator.migrate(store)
    store
  end

  defp entry_digest(entry) do
    entry
    |> Map.take(~w(seq op local_id payload))
    |> EventEnvelope.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp verify_remember(sync, outbox, entry, format, host_id) do
    %{"payload" => args, "local_id" => local_id} = entry
    %{"request_key" => key, "observed_at" => observed_at} = args
    query = from(r in Record, where: r.request_key == ^key)
    before = Repo.one(query)
    assert :ok = OutboxSync.sync_now(sync)
    assert_receive {:remember, ^format, "memory::remember", ^args, {:ok, %{"id" => remote_id}}}

    assert [%Record{id: ^remote_id, host_id: ^host_id, content: content} = persisted] =
             Repo.all(query)

    assert content == args["content"]
    assert DateTime.to_iso8601(persisted.observed_at) == observed_at

    case format do
      "json_v2" ->
        assert is_nil(before)
        assert [retained] = Local.pending_outbox(outbox, 2)
        assert entry_digest(retained) == entry_digest(entry)
        assert retained["attempts"] == entry["attempts"] + 1
        assert retained["last_error"] == "timeout"
        assert %{"outbox_pending" => 1, "outbox_failed" => 0} = Local.stats(outbox)
        assert {:ok, %{"id" => ^local_id, "sync" => "pending"}} = Local.get(outbox, local_id)

      "etf_v1" ->
        assert %Record{id: ^remote_id} = before

        assert %{"outbox_pending" => 0, "outbox_failed" => 0, "local_records" => 1} =
                 Local.stats(outbox)

        assert {:ok, %{"id" => ^remote_id, "local_id" => ^local_id, "sync" => "synced"}} =
                 Local.get(outbox, local_id)

        assert is_binary(Local.get_state(outbox, "last_sync_at"))
    end
  end

  defp source(host), do: %{id: "frozen-" <> host, application: "wire-test"}

  defp open_spools(dir) do
    {:ok, memory} =
      MemorySpool.start_link(
        database: Path.join(dir, "memory.db"),
        name: nil,
        retry_base_ms: 100,
        retry_max_ms: 100
      )

    {:ok, diagnostics} = Spool.start_link(path: Path.join(dir, "diagnostics.db"))
    {memory, diagnostics}
  end

  defp identity(memory, diagnostics) do
    [envelope] = MemorySpool.next_batch(memory, 1, 524_288)
    {:ok, [row]} = Spool.ready(diagnostics, 1)

    :crypto.hash(:sha256, [EventEnvelope.encode!(envelope), row["body"], row["forward_digest"]])
    |> Base.encode16(case: :lower)
  end

  defp wait_until_retryable(memory, diagnostics, expected, left) do
    case {MemorySpool.next_batch(memory, 1, 524_288), Spool.ready(diagnostics, 1)} do
      {[_], {:ok, [_]}} ->
        assert identity(memory, diagnostics) == expected

      _ ->
        assert left > 0, "retained events did not become retryable"
        Process.sleep(50)
        wait_until_retryable(memory, diagnostics, expected, left - 1)
    end
  end
end

Logger.configure(level: :warning)

case System.argv() do
  ["legacy-write", dir, host, id] -> HostAgentFrozenDelivery.legacy_write(dir, host, id)
  [legacy_dir] -> HostAgentFrozenDelivery.verify(legacy_dir)
  _ -> raise "provide the precompiled legacy checkout directory"
end
