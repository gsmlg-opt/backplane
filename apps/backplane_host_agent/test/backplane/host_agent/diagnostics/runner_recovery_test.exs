defmodule Backplane.HostAgent.Diagnostics.RunnerRecoveryTest do
  use ExUnit.Case, async: true

  alias Backplane.DiagnosticsClient.{Envelope, ProducerEpoch, Receipt, Redaction}
  alias Backplane.HostAgent.Diagnostics.{Spool, Uploader}
  alias Backplane.HostAgent.Diagnostics.Supervisor, as: DiagnosticsSupervisor
  alias Backplane.HostAgent.Diagnostics.Collectors.{Cursor, Runner}

  @moduletag :tmp_dir
  @source %{
    id: "collector-source",
    application: "test",
    critical: true,
    enabled: true,
    repository: nil,
    service_instance: nil
  }

  defmodule Gateway do
    def push(_, "diagnostics_sync", %{"batch_id" => id, "events" => entries}, _) do
      {:ok, Receipt.response(:remote, id, Enum.map(entries, &Receipt.result(&1, "stored")))}
    end

    def push(_, "diagnostics_seal_epoch", payload, _),
      do: {:ok, Map.put(payload, "status", "sealed")}
  end

  for disposition <- [:expired, :dead_letter] do
    @disposition disposition
    test "a crash after local commit recovers #{disposition}, records loss and continues sampling",
         %{tmp_dir: dir} do
      parent = self()
      clock = :atomics.new(1, [])
      :atomics.put(clock, 1, 100)

      {:ok, spool} =
        Spool.start_link(
          path: Path.join(dir, "spool.db"),
          clock: fn -> :atomics.get(clock, 1) end,
          max_age_seconds: 10
        )

      log = Path.join(dir, "worker.log")
      cursor = Path.join(dir, "cursor.json")
      File.write!(log, "[ERROR] first\n")
      opts = runner_opts(__MODULE__.Expired, log, cursor)
      emit = fn source, record -> intake(spool, source, record) end

      crashing =
        Keyword.put(opts, :emit, fn source, record ->
          assert :ok = emit.(source, record)
          send(parent, {:committed, self(), record})
          receive do: (:release -> :ok)
        end)

      start_supervised!({Runner, crashing})
      assert :ok = Runner.trigger(__MODULE__.Expired, "worker")
      assert_receive {:committed, worker, record}, 1_000
      monitor = Process.monitor(worker)
      assert :ok = stop_supervised(Runner)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}

      case @disposition do
        :expired ->
          :atomics.put(clock, 1, 111)
          assert {:ok, :ok} = Spool.maintain(spool)

        :dead_letter ->
          {:ok, [row]} = Spool.ready(spool, 100)

          assert {:ok, :ok} =
                   Spool.settle(spool, @source.id, [
                     {record.id, row["forward_digest"], {:dead_letter, "invalid_event"}}
                   ])
      end

      opts =
        Keyword.put(opts, :prepare_observation, fn source, record ->
          DiagnosticsSupervisor.prepare_observation(
            %{@source.id => @source},
            source,
            record,
            spool
          )
        end)

      runner = start_supervised!({Runner, Keyword.put(opts, :emit, emit)})
      send(runner, :sample)
      assert eventually(fn -> Runner.health(__MODULE__.Expired)["samples"] == 1 end)
      assert {:ok, saved} = Cursor.load(cursor)
      [target] = Map.values(saved["targets"])
      assert target["pending"] == []

      assert %{"count" => 1, "by_reason" => by_reason, "last" => %{"event_id" => id}} =
               target["losses"]

      assert by_reason == %{Atom.to_string(@disposition) => 1}
      assert id == record.id
      File.write!(log, "[ERROR] next\n", [:append])
      send(runner, :sample)
      assert eventually(fn -> Runner.health(__MODULE__.Expired)["samples"] == 2 end)
      assert {:ok, ready} = Spool.ready(spool, 100)

      assert Enum.any?(ready, fn row ->
               Formata.JSON.decode!(row["body"])["event_type"] == "log_error"
             end)

      assert :ok = stop_supervised(Runner)
      runner = start_supervised!({Runner, Keyword.put(opts, :emit, emit)})
      send(runner, :sample)
      assert eventually(fn -> Runner.health(__MODULE__.Expired)["samples"] == 1 end)
      assert {:ok, saved} = Cursor.load(cursor)
      assert Enum.map(Map.values(saved["targets"]), & &1["losses"]["count"]) == [1]
    end
  end

  test "a mixed pending batch persists individual successes and dead letters while retrying unknown delivery",
       %{tmp_dir: dir} do
    {:ok, spool} = Spool.start_link(path: Path.join(dir, "spool.db"))
    log = Path.join(dir, "worker.log")
    cursor = Path.join(dir, "cursor.json")
    File.write!(log, "")
    opts = runner_opts(__MODULE__.Mixed, log, cursor)
    [target] = Runner.targets(Keyword.fetch!(opts, :targets))

    records =
      Enum.map(1..3, fn sequence ->
        %{
          "id" => "pending-#{sequence}",
          "fields" => %{
            "producer_epoch" => "old",
            "source_sequence" => sequence,
            "event_type" => "log_error",
            "occurred_at" => "2026-12-02T03:04:05Z",
            "quality" => %{"redaction_policy_version" => 1}
          }
        }
      end)

    [first, lost, waiting] = records
    assert :ok = intake(spool, @source.id, %{id: first["id"], fields: first["fields"]})
    assert :ok = intake(spool, @source.id, %{id: lost["id"], fields: lost["fields"]})
    {:ok, rows} = Spool.ready(spool, 100)
    by_id = Map.new(rows, &{&1["event_id"], &1})

    assert {:ok, :ok} =
             Spool.settle(spool, @source.id, [
               {first["id"], by_id[first["id"]]["forward_digest"], {:ack, "stored"}},
               {lost["id"], by_id[lost["id"]]["forward_digest"], {:dead_letter, "invalid_event"}}
             ])

    assert :ok =
             Cursor.save(cursor, %{
               "epoch" => "old",
               "sequences" => %{@source.id => 3},
               "targets" => %{target.key => %{"snapshot" => %{}, "pending" => records}}
             })

    retry = :atomics.new(1, [])

    opts =
      Keyword.put(opts, :emit, fn source, record ->
        if record.id == waiting["id"] and :atomics.get(retry, 1) == 0,
          do: {:error, :unknown_receipt},
          else: intake(spool, source, record)
      end)

    runner = start_supervised!({Runner, opts})
    send(runner, :sample)
    assert eventually(fn -> Runner.health(__MODULE__.Mixed)["failures"] == 1 end)
    assert {:ok, saved} = Cursor.load(cursor)
    assert get_in(saved, ["targets", target.key, "pending"]) == [waiting]
    assert get_in(saved, ["targets", target.key, "losses", "count"]) == 1
    send(runner, :sample)
    assert eventually(fn -> Runner.health(__MODULE__.Mixed)["failures"] == 2 end)
    assert {:ok, again} = Cursor.load(cursor)
    assert again == saved
    :atomics.put(retry, 1, 1)
    send(runner, :sample)
    assert eventually(fn -> Runner.health(__MODULE__.Mixed)["samples"] == 1 end)
    assert {:ok, recovered} = Cursor.load(cursor)
    assert get_in(recovered, ["targets", target.key, "pending"]) == []
    assert get_in(recovered, ["targets", target.key, "losses", "count"]) == 1
  end

  test "first persisted envelopes remain byte-identical across source metadata changes and restart",
       %{tmp_dir: dir} do
    parent = self()
    {:ok, spool} = Spool.start_link(path: Path.join(dir, "spool.db"))
    log = Path.join(dir, "worker.log")
    cursor = Path.join(dir, "cursor.json")
    File.write!(log, "[ERROR] sensitive fixture\n")
    before = %{@source | repository: "org/before", service_instance: "instance-before"}
    after_change = %{@source | repository: "org/after", service_instance: "instance-after"}
    opts = runner_opts(__MODULE__.Frozen, log, cursor)

    prepare = fn sources ->
      fn source, record ->
        DiagnosticsSupervisor.prepare_observation(sources, source, record, spool)
      end
    end

    crashing =
      opts
      |> Keyword.put(:prepare_observation, prepare.(%{before.id => before}))
      |> Keyword.put(:emit, fn source, record ->
        assert :ok =
                 DiagnosticsSupervisor.emit_observation(
                   %{before.id => before},
                   source,
                   record,
                   spool
                 )

        send(parent, {:frozen, self(), record})
        receive do: (:release -> :ok)
      end)

    start_supervised!({Runner, crashing})
    assert :ok = Runner.trigger(__MODULE__.Frozen, "worker")
    assert_receive {:frozen, worker, original}, 1_000
    assert original.fields["version"]["repository"] == "org/before"
    assert original.fields["service_instance"] == "instance-before"
    assert is_binary(original.digest)
    monitor = Process.monitor(worker)
    assert :ok = stop_supervised(Runner)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}

    resumed =
      opts
      |> Keyword.put(:prepare_observation, prepare.(%{after_change.id => after_change}))
      |> Keyword.put(:emit, fn source, record ->
        send(parent, {:resumed_frozen, record})

        DiagnosticsSupervisor.emit_observation(
          %{after_change.id => after_change},
          source,
          record,
          spool
        )
      end)

    runner = start_supervised!({Runner, resumed})
    send(runner, :sample)
    assert_receive {:resumed_frozen, ^original}, 1_000
    assert eventually(fn -> Runner.health(__MODULE__.Frozen)["samples"] == 1 end)
    assert {:ok, rows} = Spool.ready(spool, 100)
    assert Enum.count(rows, &(&1["event_id"] == original.id)) == 1
    original_body = Enum.find(rows, &(&1["event_id"] == original.id))
    assert Formata.JSON.decode!(original_body["body"]) == original.fields
    disabled = %{after_change | enabled: false}

    assert {:error, :collector_source_unavailable} =
             DiagnosticsSupervisor.prepare_observation(
               %{disabled.id => disabled},
               disabled.id,
               %{"id" => original.id, "fields" => original.fields, "digest" => original.digest},
               spool
             )
  end

  test "normal collector sampling rotates and closes its completed producer epoch before remote settlement",
       %{tmp_dir: dir} do
    parent = self()
    {:ok, spool} = Spool.start_link(path: Path.join(dir, "spool.db"))
    log = Path.join(dir, "worker.log")
    cursor = Path.join(dir, "cursor.json")
    File.write!(log, "")
    sources = %{@source.id => @source}

    opts =
      runner_opts(__MODULE__.Epoch, log, cursor)
      |> Keyword.put(:epoch_max_samples, 2)
      |> Keyword.put(:prepare_observation, fn source, record ->
        DiagnosticsSupervisor.prepare_observation(sources, source, record, spool)
      end)
      |> Keyword.put(:emit, fn source, record ->
        DiagnosticsSupervisor.emit_observation(sources, source, record, spool)
      end)
      |> Keyword.put(:close_epoch, fn source, epoch ->
        result = Spool.close_epoch(spool, source, epoch)
        send(parent, {:producer_closed, source, epoch, result})
        result
      end)

    runner = start_supervised!({Runner, opts})

    for count <- 1..3 do
      send(runner, :sample)
      assert eventually(fn -> Runner.health(__MODULE__.Epoch)["samples"] == count end)
    end

    assert_receive {:producer_closed, source, old, {:ok, :ok}}
    assert source == @source.id
    assert {:ok, rows} = Spool.ready(spool, 100)
    events = Enum.map(rows, &Formata.JSON.decode!(&1["body"]))
    assert Enum.count(events, &(&1["producer_epoch"] == old)) == 2
    assert [%{"source_sequence" => 1}] = Enum.reject(events, &(&1["producer_epoch"] == old))
    assert {:ok, []} = Spool.closing_epochs(spool)

    assert {:ok, :ok} =
             Spool.settle(
               spool,
               source,
               Enum.map(rows, &{&1["event_id"], &1["forward_digest"], {:ack, "stored"}})
             )

    assert {:ok, [%{"source_id" => ^source, "epoch" => ^old}]} = Spool.closing_epochs(spool)
  end

  test "each source advances only its persisted epochs across failed samples, restarts and source removal",
       %{tmp_dir: dir} do
    {:ok, spool} = Spool.start_link(path: Path.join(dir, "spool.db"))
    log = Path.join(dir, "worker.log")
    cursor = Path.join(dir, "cursor.json")
    File.write!(log, "")

    assert :ok =
             Cursor.save(cursor, %{
               "targets" => %{},
               "sequences" => %{},
               "operator_metadata" => %{"keep" => true}
             })

    second = %{@source | id: "second-source"}
    sources = %{@source.id => @source, second.id => second}
    allow_second = :atomics.new(1, [])

    targets = [
      %{"id" => "first", "source_id" => @source.id, "log_path" => log},
      %{"id" => "second", "source_id" => second.id, "log_path" => log}
    ]

    opts =
      runner_opts(__MODULE__.PerSource, log, cursor)
      |> Keyword.put(:targets, targets)
      |> Keyword.put(:epoch_max_samples, 1)
      |> Keyword.put(:prepare_observation, fn source, record ->
        if source == second.id and :atomics.get(allow_second, 1) == 0,
          do: {:error, :controlled_unavailable},
          else: DiagnosticsSupervisor.prepare_observation(sources, source, record, spool)
      end)
      |> Keyword.put(:emit, fn source, record ->
        DiagnosticsSupervisor.emit_observation(sources, source, record, spool)
      end)
      |> Keyword.put(:close_epoch, fn source, epoch -> Spool.close_epoch(spool, source, epoch) end)

    runner = start_supervised!({Runner, opts})
    for count <- 1..5, do: sample_once(runner, __MODULE__.PerSource, count)
    :atomics.put(allow_second, 1, 1)
    sample_once(runner, __MODULE__.PerSource, 6)
    assert {:ok, rows} = Spool.ready(spool, 100)

    first_epochs =
      rows
      |> Enum.filter(&(&1["source_id"] == @source.id))
      |> Enum.map(&Formata.JSON.decode!(&1["body"])["producer_epoch"])

    assert Enum.map(first_epochs, &(ProducerEpoch.parse(&1) |> elem(1))) |> Enum.sort() == [
             1,
             2,
             3
           ]

    assert {:ok, :connected} = Uploader.drain_once(spool, Gateway, self(), {100, 524_288})
    assert {:ok, rows} = Spool.ready(spool, 100)

    second_epoch =
      rows
      |> Enum.find(&(&1["source_id"] == second.id))
      |> Map.fetch!("body")
      |> Formata.JSON.decode!()
      |> Map.fetch!("producer_epoch")

    assert {_, 1} = ProducerEpoch.parse(second_epoch)

    for _ <- 1..4,
        do:
          assert({:ok, :connected} = Uploader.drain_once(spool, Gateway, self(), {100, 524_288}))

    assert {:ok, :ok} = Spool.maintain(spool)

    for count <- 7..18 do
      sample_once(runner, __MODULE__.PerSource, count)

      for _ <- 1..4,
          do:
            assert(
              {:ok, :connected} = Uploader.drain_once(spool, Gateway, self(), {100, 524_288})
            )

      assert {:ok, :ok} = Spool.maintain(spool)
    end

    assert {:ok, %{"compact_ranges" => 2}} = Spool.storage_health(spool)
    assert {:ok, before_restart} = Cursor.load(cursor)
    assert before_restart["operator_metadata"] == %{"keep" => true}
    assert :ok = stop_supervised(Runner)
    runner = start_supervised!({Runner, opts})
    sample_once(runner, __MODULE__.PerSource, 1)
    sample_once(runner, __MODULE__.PerSource, 2)
    assert {:ok, after_restart} = Cursor.load(cursor)

    for source <- Map.keys(sources) do
      previous = get_in(before_restart, ["producers", source, "epoch"])
      assert get_in(after_restart, ["producers", source, "epoch"]) == ProducerEpoch.next(previous)
    end

    assert :ok = stop_supervised(Runner)
    runner = start_supervised!({Runner, Keyword.put(opts, :targets, [hd(targets)])})
    sample_once(runner, __MODULE__.PerSource, 1)
    assert {:ok, after_removal} = Cursor.load(cursor)

    assert get_in(after_removal, ["producers", second.id]) ==
             get_in(after_restart, ["producers", second.id])

    assert after_removal["operator_metadata"] == %{"keep" => true}
  end

  defp sample_once(runner, name, count) do
    send(runner, :sample)

    assert eventually(fn ->
             health = Runner.health(name)
             health["samples"] + health["failures"] == count
           end)
  end

  defp runner_opts(name, log, cursor) do
    [
      name: name,
      targets: [%{"id" => "worker", "source_id" => @source.id, "log_path" => log}],
      cursor_path: cursor,
      platform: :unsupported,
      interval_ms: 3_600_000
    ]
  end

  defp intake(spool, source, %{id: id, fields: fields}) do
    event =
      Map.merge(fields, %{
        "event_id" => id,
        "source_id" => source,
        "application" => @source.application,
        "schema_version" => 1
      })
      |> Redaction.project()

    {:ok, _, digest} = Envelope.seal(event)
    entries = [Receipt.entry(event, digest)]
    reply = Spool.ingest(spool, @source, id, entries)

    case Receipt.reconcile(reply, :local, id, entries)[id] do
      %{"status" => status} when status in ~w(stored duplicate) ->
        :ok

      %{"status" => "permanent_rejection", "reason" => reason}
      when reason in ~w(expired dead_letter) ->
        {:terminal_loss, reason}

      _ ->
        {:error, :unavailable}
    end
  end

  defp eventually(check, attempts \\ 200)
  defp eventually(check, 0), do: check.()

  defp eventually(check, attempts) do
    if check.(),
      do: true,
      else:
        (
          Process.sleep(10)
          eventually(check, attempts - 1)
        )
  end
end
