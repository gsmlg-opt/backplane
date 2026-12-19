defmodule Backplane.Memory.Workers.HostSnapshotWorkerTest do
  use Backplane.Memory.DataCase, async: false

  import Backplane.Memory.IngestFixtures

  alias Backplane.Memory.Events.{Event, Store}
  alias Backplane.Memory.HostSnapshots.State
  alias Backplane.Memory.Workers.{DistillWorker, EmbedRecordsWorker, HostSnapshotWorker}
  alias Backplane.Memory.{Ingest, Record, Records}

  defp snapshot(host, n) do
    valid_event(%{
      "host_id" => host,
      "agent_id" => "host-collector",
      "client_id" => "host_collector",
      "integration" => "host_collector",
      "event_type" => "host.snapshot.collected",
      "idempotency_key" => "host_collector:host:local:#{n}",
      "payload" => %{
        "collector" => "host",
        "unit" => "local",
        "complete" => true,
        "items" => [%{"hostname" => host, "listening" => [%{"port" => 4000 + n}]}]
      }
    })
    |> Map.drop(["session_id", "sequence"])
  end

  defp ingest(host, events) do
    assert {:ok, %{"results" => results}} =
             Ingest.ingest_batch(ingest_auth_context(host), %{
               "batch_id" => Ecto.UUID.generate(),
               "host_id" => host,
               "events" => events
             })

    results
  end

  defp assert_no_promotion(host) do
    for worker <- [HostSnapshotWorker, EmbedRecordsWorker, DistillWorker] do
      Styx.Testing.refute_enqueued(repo(), worker: worker)
    end

    refute repo().exists?(from(r in Record, where: r.host_id == ^host))
    refute repo().exists?(from(s in State, where: s.host_id == ^host))
  end

  test "changed snapshots and offline replays persist only as events with stable ACKs" do
    Styx.Testing.with_testing_mode(:manual, fn ->
      host = Ecto.UUID.generate()
      events = Enum.map(1..100, &snapshot(host, &1))
      accepted = ingest(host, events)

      assert length(accepted) == 100
      assert Enum.all?(accepted, &(&1["status"] == "accepted"))
      assert Enum.map(accepted, & &1["event_id"]) == Enum.map(events, & &1["event_id"])

      assert ingest(host, Enum.reverse(events)) ==
               Enum.map(Enum.reverse(accepted), &Map.put(&1, "status", "duplicate"))

      assert repo().aggregate(from(e in Event, where: e.host_id == ^host), :count) == 100
      assert_no_promotion(host)
    end)
  end

  test "snapshots preserve per-event ACKs alongside regular session events and invalid inputs" do
    Styx.Testing.with_testing_mode(:manual, fn ->
      host = Ecto.UUID.generate()
      regular = valid_event(%{"host_id" => host})
      invalid = Map.put(snapshot(host, 2), "payload_hash", "bad")

      assert [
               %{"status" => "accepted", "server_event_id" => id},
               %{"status" => "rejected", "retryable" => false},
               %{"status" => "accepted", "server_event_id" => regular_id}
             ] = ingest(host, [snapshot(host, 1), invalid, regular])

      assert repo().get!(Event, id).event_type == "host.snapshot.collected"
      assert repo().get!(Event, regular_id).session_id == regular["session_id"]
      assert_no_promotion(host)
    end)
  end

  test "single-event appends do not enqueue jobs and previously queued retries are inert" do
    Styx.Testing.with_testing_mode(:manual, fn ->
      host = Ecto.UUID.generate()

      assert {:ok, event} =
               Store.append(%{
                 stream_id: "host_collector:#{host}",
                 event_type: "host.snapshot.collected",
                 host_id: host,
                 agent_id: "host-collector",
                 integration: "host_collector",
                 payload: snapshot(host, 1)["payload"],
                 occurred_at: DateTime.utc_now()
               })

      assert_no_promotion(host)

      {:ok, memory} =
        Records.remember(%{
          "kind" => "fact",
          "writer" => "user",
          "host_id" => host,
          "subjects" => [%{"type" => "host", "key" => host}],
          "observed_at" => DateTime.add(event.occurred_at, -60),
          "property" => "listening_ports",
          "content" => "Obtain the port from configuration"
        })

      # Simulate a job persisted by a pre-upgrade gateway, then retries after upgrade.
      assert {:ok, _} = %{"event_id" => event.id} |> HostSnapshotWorker.new() |> Styx.insert()
      assert %{success: 1, failure: 0} = Styx.drain_queue(queue: :memory)

      for id <- [event.id, Ecto.UUID.generate()] do
        assert :ok = HostSnapshotWorker.perform(%Styx.Job{args: %{"event_id" => id}})
      end

      assert [^memory] = repo().all(from(r in Record, where: r.host_id == ^host))
      assert {:cancel, :invalid_arguments} = HostSnapshotWorker.perform(%Styx.Job{args: %{}})
    end)
  end
end
