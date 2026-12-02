defmodule Backplane.HostAgent.Diagnostics.SpoolCapacityRecoveryTest do
  use ExUnit.Case, async: true

  alias Backplane.DiagnosticsClient.{Envelope, Receipt}
  alias Backplane.HostAgent.Diagnostics.Spool

  @moduletag :tmp_dir
  @source %{id: "capacity-recovery", application: "test", critical: true}

  @tag timeout: 120_000
  test "an existing dense spool can close and reclaim receipts using its control-write reserve",
       %{tmp_dir: dir} do
    path = Path.join(dir, "events.db")
    limit = 2 * 1024 * 1024
    {:ok, spool} = Spool.start_link(path: path, max_bytes: 512 * 1024, disk_max_bytes: 2 * limit)

    %{db: owner} = :sys.get_state(spool)

    assert {:ok, %Turso.Result{rows: [%{"max_page_count" => 256}]}} =
             Turso.query(owner, "PRAGMA max_page_count=256")

    for table <-
          ~w(diagnostics_closed_epochs diagnostics_epoch_confirmations diagnostics_epoch_ranges) do
      assert {:ok, _} = Turso.query(owner, "DROP TABLE " <> table)
    end

    now = System.system_time(:second)

    # Recreate confirmed receipt rows from the previous layout through its owner.
    # The current admission code requires the new lifecycle tables, so the old
    # layout is populated with the previous confirmed-row representation.
    retained =
      Enum.reduce_while(1..10_000, 0, fn sequence, count ->
        item = entry("legacy", sequence)

        result =
          Turso.query(
            owner,
            """
            INSERT INTO diagnostics_entries
            (source_id, event_id, epoch, sequence, ingress_digest, forward_digest, body, bytes,
             priority, state, first_seen, due_at, disposed_at, reason)
            VALUES (?, ?, 'legacy', ?, ?, ?, NULL, 0, 1, 'confirmed', ?, ?, ?, 'stored')
            """,
            [
              @source.id,
              item["event"]["event_id"],
              sequence,
              item["digest"],
              item["digest"],
              now,
              now,
              now
            ]
          )

        case result do
          {:ok, _} ->
            assert {:ok, %Turso.Result{rows: [%{"page_count" => pages}]}} =
                     Turso.query(owner, "PRAGMA page_count")

            if pages == 256, do: {:halt, count + 1}, else: {:cont, count + 1}

          {:error, error} ->
            assert String.downcase(inspect(error)) =~ "full"
            {:halt, count}
        end
      end)

    assert {:ok, _} = Turso.query(owner, "PRAGMA wal_checkpoint(TRUNCATE)")
    assert File.stat!(path).size >= 252 * 4096
    assert File.stat!(path).size <= limit - 1024 * 1024

    assert {:ok, %Turso.Result{rows: [%{"freelist_count" => 0}]}} =
             Turso.query(owner, "PRAGMA freelist_count")

    assert {:ok, %Turso.Result{rows: []}} =
             Turso.query(owner, """
             SELECT name FROM sqlite_master WHERE type = 'table' AND name IN
             ('diagnostics_closed_epochs', 'diagnostics_epoch_confirmations', 'diagnostics_epoch_ranges')
             """)

    GenServer.stop(spool)
    {:ok, reopened} = Spool.start_link(path: path, max_bytes: 512 * 1024, disk_max_bytes: limit)

    assert {:ok,
            %{"body_bytes" => 0, "retained_credentials" => ^retained, "disk_bytes" => physical}} =
             Spool.storage_health(reopened)

    assert physical >= 252 * 4096
    assert physical < limit - 64 * 1024

    assert %{"receipts" => [%{"status" => "retryable_rejection", "reason" => "disk_capacity"}]} =
             Spool.ingest(reopened, @source, "full", [entry("next", 1)])

    assert {:ok, :ok} = Spool.close_epoch(reopened, @source.id, "legacy")
    assert {:ok, :ok} = Spool.confirm_epoch(reopened, @source.id, "legacy")

    for _ <- 1..div(retained + 999, 1000), do: assert({:ok, :ok} = Spool.maintain(reopened))

    assert {:ok,
            %{
              "retained_credentials" => 0,
              "reclaimed_confirmed" => ^retained,
              "disk_bytes" => after_reclaim
            }} =
             Spool.storage_health(reopened)

    assert after_reclaim <= limit

    assert %{"receipts" => [%{"reason" => "epoch_sealed"}]} =
             Spool.ingest(reopened, @source, "late", [entry("legacy", 1)])

    assert %{"receipts" => [%{"status" => "stored"}]} =
             Spool.ingest(reopened, @source, "recovered", [entry("next", 1)])
  end

  defp entry(epoch, sequence) do
    event = %{
      "schema_version" => 1,
      "event_type" => "exception",
      "event_id" => "#{epoch}-#{sequence}",
      "source_id" => @source.id,
      "application" => @source.application,
      "producer_epoch" => epoch,
      "source_sequence" => sequence,
      "occurred_at" => "2026-12-02T03:04:05Z",
      "quality" => %{"redaction_policy_version" => 1}
    }

    {:ok, _, digest} = Envelope.seal(event)
    Receipt.entry(event, digest)
  end
end
