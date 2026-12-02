defmodule Backplane.HostAgent.Diagnostics.SpoolLifecycleTest do
  use ExUnit.Case, async: true

  alias Backplane.DiagnosticsClient.{Envelope, ProducerEpoch, Receipt}
  alias Backplane.HostAgent.Diagnostics.{Spool, Uploader}

  @moduletag :tmp_dir
  @source %{id: "lifecycle-source", application: "test", critical: true}

  def push(_channel, "diagnostics_seal_epoch", payload, _timeout) do
    {:ok, Map.put(payload, "status", "sealed")}
  end

  def push(_channel, "diagnostics_sync", batch, _timeout) do
    assert {:ok, id, entries} = Receipt.validate_batch(batch, :remote)
    Enum.each(entries, fn entry -> assert {:ok, _, _, _} = Receipt.validate_entry(entry) end)
    {:ok, Receipt.response(:remote, id, Enum.map(entries, &Receipt.result(&1, "stored")))}
  end

  defmodule LegacySeal do
    def push(_channel, "diagnostics_seal_epoch", _payload, _timeout),
      do: {:ok, %{"status" => "sealed"}}
  end

  defmodule PartialSeal do
    def push(_channel, "diagnostics_seal_epoch", %{"producer_epoch" => "refused"}, _timeout),
      do: {:error, %{"code" => "unauthorized"}}

    def push(_channel, "diagnostics_seal_epoch", payload, _timeout),
      do: {:ok, Map.put(payload, "status", "sealed")}
  end

  test "unknown closures cannot grow markers and legacy local seals require remote confirmation",
       %{tmp_dir: dir} do
    {:ok, spool} = Spool.start_link(path: Path.join(dir, "events.db"))
    assert {:error, :unknown_epoch} = Spool.close_epoch(spool, @source.id, "unknown")
    assert {:ok, %{"closed_epochs" => 0}} = Spool.storage_health(spool)
    assert stored?(Spool.ingest(spool, @source, "batch", [entry("legacy", 1)]))
    assert {:ok, :connected} = Uploader.drain_once(spool, __MODULE__, self(), {100, 524_288})
    assert {:ok, :ok} = Spool.seal_epoch(spool, @source.id, "legacy")
    assert {:ok, :ok} = Spool.maintain(spool)

    assert {:ok, %{"retained_credentials" => 1, "reclaimed_confirmed" => 0}} =
             Spool.storage_health(spool)

    assert {:ok, :connected} = Uploader.seal_once(spool, __MODULE__, self())
    assert {:ok, :ok} = Spool.maintain(spool)

    assert {:ok, %{"retained_credentials" => 0, "reclaimed_confirmed" => 1}} =
             Spool.storage_health(spool)
  end

  test "one refused closure does not starve another epoch or ordinary event delivery", %{
    tmp_dir: dir
  } do
    {:ok, spool} = Spool.start_link(path: Path.join(dir, "events.db"))

    for epoch <- ["refused", "accepted"] do
      assert stored?(Spool.ingest(spool, @source, "batch", [entry(epoch, 1)]))
      confirm(spool)
      assert {:ok, :ok} = Spool.close_epoch(spool, @source.id, epoch)
    end

    assert {:error, :unauthorized} = Uploader.seal_once(spool, PartialSeal, self())
    assert {:ok, :ok} = Spool.maintain(spool)

    assert {:ok, %{"retained_credentials" => 1, "reclaimed_confirmed" => 1}} =
             Spool.storage_health(spool)

    assert {:ok, []} = Spool.closing_epochs(spool)
    assert stored?(Spool.ingest(spool, @source, "new", [entry("active", 1)]))
  end

  test "explicit closure waits for settled delivery and bound remote confirmation", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "events.db")
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 100)
    {:ok, spool} = Spool.start_link(path: path, clock: fn -> :atomics.get(clock, 1) end)
    item = entry("epoch-a", 1)
    assert stored?(Spool.ingest(spool, @source, "batch", [item]))
    assert {:ok, :ok} = Spool.maintain(spool)
    assert {:ok, :ok} = Spool.close_epoch(spool, @source.id, "epoch-a")
    assert {:ok, []} = Spool.closing_epochs(spool)

    assert %{"receipts" => [%{"status" => "duplicate"}]} =
             Spool.ingest(spool, @source, "retry", [item])

    assert %{"receipts" => [%{"reason" => "epoch_closed"}]} =
             Spool.ingest(spool, @source, "new", [entry("epoch-a", 2)])

    confirm(spool)
    assert {:error, :unsupported_capability} = Uploader.seal_once(spool, LegacySeal, self())

    assert {:ok, %{"retained_credentials" => 1, "sealed_epochs" => 0}} =
             Spool.storage_health(spool)

    :atomics.put(clock, 1, 161)
    assert {:ok, :connected} = Uploader.seal_once(spool, __MODULE__, self())
    assert {:ok, :ok} = Spool.maintain(spool)

    assert {:ok, %{"retained_credentials" => 0, "reclaimed_confirmed" => 1}} =
             Spool.storage_health(spool)

    assert %{"receipts" => [%{"reason" => "epoch_sealed"}]} =
             Spool.ingest(spool, @source, "late", [item])

    GenServer.stop(spool)
    {:ok, spool} = Spool.start_link(path: path)

    assert %{"receipts" => [%{"reason" => "epoch_sealed"}]} =
             Spool.ingest(spool, @source, "after-restart", [item])

    assert {:ok, :ok} = Spool.maintain(spool)
    assert {:ok, %{"reclaimed_confirmed" => 1}} = Spool.storage_health(spool)
  end

  @tag timeout: 120_000
  test "real Turso storage reuses pages across traffic exceeding its disk quota", %{tmp_dir: dir} do
    limit = 2 * 1024 * 1024

    {:ok, spool} =
      Spool.start_link(
        path: Path.join(dir, "events.db"),
        max_bytes: 512 * 1024,
        disk_max_bytes: limit
      )

    bytes =
      for epoch <- Stream.iterate(ProducerEpoch.first(), &ProducerEpoch.next/1) |> Enum.take(24),
          reduce: 0 do
        total ->
          events = Enum.map(1..100, &entry(epoch, &1, true))

          Enum.each(Enum.chunk_every(events, 25), fn batch ->
            reply = Spool.ingest(spool, @source, "batch", batch)
            assert Enum.all?(reply["receipts"], &(&1["status"] == "stored")), inspect(reply)
            assert {:ok, %{"disk_bytes" => physical}} = Spool.storage_health(spool)
            assert physical <= limit

            assert {:ok, :connected} =
                     Uploader.drain_once(spool, __MODULE__, self(), {100, 524_288})
          end)

          assert {:ok, :ok} = Spool.close_epoch(spool, @source.id, epoch)
          assert {:ok, :connected} = Uploader.seal_once(spool, __MODULE__, self())
          assert {:ok, :ok} = Spool.maintain(spool)

          assert {:ok, %{"disk_bytes" => disk, "retained_credentials" => 0}} =
                   Spool.storage_health(spool)

          assert disk <= limit

          total +
            Enum.reduce(events, 0, fn item, sum ->
              {:ok, wire, _} = Envelope.seal(item["event"])
              sum + byte_size(wire)
            end)
      end

    assert bytes > limit * 4
    assert stored?(Spool.ingest(spool, @source, "still-online", [entry("final", 1)]))

    assert {:ok,
            %{
              "reclaimed_confirmed" => 2400,
              "sealed_epochs" => 24,
              "compact_ranges" => 1,
              "compacted_epochs" => 24
            }} =
             Spool.storage_health(spool)
  end

  test "compacted epochs preserve holes, source and producer boundaries across restart", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "events.db")
    {:ok, spool} = Spool.start_link(path: path)

    [first, second, third] =
      Stream.iterate(ProducerEpoch.first(), &ProducerEpoch.next/1) |> Enum.take(3)

    for epoch <- [first, third] do
      assert stored?(Spool.ingest(spool, @source, "batch", [entry(epoch, 1)]))
      confirm(spool)
      assert {:ok, :ok} = Spool.close_epoch(spool, @source.id, epoch)
      assert {:ok, :connected} = Uploader.seal_once(spool, __MODULE__, self())
      assert {:ok, :ok} = Spool.maintain(spool)
    end

    assert {:ok, %{"compact_ranges" => 2, "compacted_epochs" => 2}} = Spool.storage_health(spool)
    GenServer.stop(spool)
    {:ok, spool} = Spool.start_link(path: path)
    assert {:ok, :ok} = Spool.close_epoch(spool, @source.id, first)
    assert {:ok, :ok} = Spool.confirm_epoch(spool, @source.id, first)
    assert {:ok, []} = Spool.closing_epochs(spool)

    assert %{"receipts" => [%{"reason" => "epoch_sealed"}]} =
             Spool.ingest(spool, @source, "late", [entry(first, 5)])

    assert stored?(Spool.ingest(spool, @source, "hole", [entry(second, 1)]))
    confirm(spool)
    assert {:ok, :ok} = Spool.close_epoch(spool, @source.id, second)
    assert {:ok, :connected} = Uploader.seal_once(spool, __MODULE__, self())
    assert {:ok, :ok} = Spool.maintain(spool)

    assert {:ok,
            %{
              "compact_ranges" => 1,
              "compacted_epochs" => 3,
              "reclaimed_confirmed" => 3,
              "closed_epochs" => 3
            }} = Spool.storage_health(spool)

    other_source = %{@source | id: "other"}

    assert stored?(
             Spool.ingest(spool, other_source, "other", [entry(first, 1, false, other_source)])
           )

    assert stored?(
             Spool.ingest(spool, @source, "other-family", [entry(ProducerEpoch.first(), 1)])
           )
  end

  test "maintenance interruption rolls back counters and recovers without reopening a sealed epoch",
       %{tmp_dir: dir} do
    path = Path.join(dir, "events.db")
    parent = self()

    {:ok, spool} =
      Spool.start_link(
        path: path,
        maintenance_hook: fn :summarized ->
          send(parent, :during_reclamation)
          Process.exit(self(), :kill)
        end
      )

    Process.unlink(spool)
    item = entry("retired", 1)
    assert stored?(Spool.ingest(spool, @source, "batch", [item]))
    confirm(spool)
    assert {:ok, :ok} = Spool.close_epoch(spool, @source.id, "retired")
    assert {:ok, :ok} = Spool.confirm_epoch(spool, @source.id, "retired")
    monitor = Process.monitor(spool)
    %{db: db} = :sys.get_state(spool)
    connection_monitor = Process.monitor(db)
    caller = Task.async(fn -> catch_exit(Spool.maintain(spool)) end)
    assert_receive :during_reclamation
    assert_receive {:DOWN, ^monitor, :process, ^spool, :killed}
    assert_receive {:DOWN, ^connection_monitor, :process, ^db, _}, 1_000
    Task.await(caller)
    {:ok, reopened} = Spool.start_link(path: path)
    assert {:ok, :ok} = Spool.maintain(reopened)

    assert {:ok, %{"reclaimed_confirmed" => 1, "retained_credentials" => 0}} =
             Spool.storage_health(reopened)

    assert %{"receipts" => [%{"reason" => "epoch_sealed"}]} =
             Spool.ingest(reopened, @source, "late", [item])
  end

  test "unsealed receipts and pending delivery survive maintenance and old format upgrade", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "events.db")
    {:ok, spool} = Spool.start_link(path: path)
    confirmed = entry("open", 1)
    pending = entry("open", 2)
    assert stored?(Spool.ingest(spool, @source, "batch", [confirmed]))
    confirm(spool)
    assert stored?(Spool.ingest(spool, @source, "batch", [pending]))
    %{db: db} = :sys.get_state(spool)
    {:ok, _} = Turso.query(db, "DROP TABLE diagnostics_closed_epochs")
    GenServer.stop(spool)
    {:ok, spool} = Spool.start_link(path: path)
    assert {:ok, :ok} = Spool.maintain(spool)

    assert %{"receipts" => [%{"status" => "duplicate"}, %{"status" => "duplicate"}]} =
             Spool.ingest(spool, @source, "retry", [confirmed, pending])

    assert {:ok, [_]} = Spool.ready(spool, 100)

    assert {:ok, %{"retained_credentials" => 2, "closed_epochs" => 0}} =
             Spool.storage_health(spool)
  end

  test "closed terminal losses retain their disposition when receipt credentials are reclaimed",
       %{tmp_dir: dir} do
    clock = :atomics.new(1, [])
    :atomics.put(clock, 1, 100)

    {:ok, spool} =
      Spool.start_link(
        path: Path.join(dir, "events.db"),
        max_age_seconds: 10,
        clock: fn -> :atomics.get(clock, 1) end
      )

    entries = Enum.map(1..2, &entry("loss", &1))

    assert %{"receipts" => [%{"status" => "stored"}, %{"status" => "stored"}]} =
             Spool.ingest(spool, @source, "batch", entries)

    {:ok, rows} = Spool.ready(spool, 100)
    first = Enum.find(rows, &(&1["event_id"] == "loss-1"))

    assert {:ok, :ok} =
             Spool.settle(spool, @source.id, [
               {first["event_id"], first["forward_digest"], {:dead_letter, "invalid_event"}}
             ])

    :atomics.put(clock, 1, 111)
    assert {:ok, :ok} = Spool.maintain(spool)

    assert %{"receipts" => [%{"reason" => "dead_letter"}, %{"reason" => "expired"}]} =
             Spool.ingest(spool, @source, "retry", entries)

    assert {:ok, :ok} = Spool.close_epoch(spool, @source.id, "loss")
    assert {:ok, :connected} = Uploader.seal_once(spool, __MODULE__, self())
    assert {:ok, :ok} = Spool.maintain(spool)

    assert {:ok,
            %{
              "reclaimed_confirmed" => 0,
              "reclaimed_expired" => 1,
              "reclaimed_dead_letter" => 1,
              "retained_credentials" => 0
            }} = Spool.storage_health(spool)

    assert {:ok, []} = Spool.ready(spool, 100)
  end

  defp confirm(spool) do
    {:ok, rows} = Spool.ready(spool, 100)
    dispositions = Enum.map(rows, &{&1["event_id"], &1["forward_digest"], {:ack, "stored"}})
    assert {:ok, :ok} = Spool.settle(spool, @source.id, dispositions)
  end

  defp stored?(%{"receipts" => [%{"status" => "stored"}]}), do: true
  defp stored?(_), do: false

  defp entry(epoch, sequence, large \\ false, source \\ @source) do
    event = %{
      "schema_version" => 1,
      "event_type" => "exception",
      "event_id" => "#{epoch}-#{sequence}",
      "source_id" => source.id,
      "application" => source.application,
      "producer_epoch" => epoch,
      "source_sequence" => sequence,
      "occurred_at" => "2026-12-02T03:04:05Z",
      "quality" => %{"redaction_policy_version" => 1}
    }

    event =
      if large,
        do:
          Map.put(event, "evidence", %{
            "breadcrumbs" =>
              List.duplicate(
                %{"kind" => "checkpoint", "summary" => String.duplicate("a", 256)},
                16
              )
          }),
        else: event

    {:ok, _, digest} = Envelope.seal(event)
    Receipt.entry(event, digest)
  end
end
