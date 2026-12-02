defmodule Backplane.HostAgent.Diagnostics.Spool do
  @moduledoc "Host-owned diagnostics storage with durable identities and independently bounded bodies."

  use GenServer

  alias Backplane.DiagnosticsClient.{Envelope, ProducerEpoch, Receipt, Redaction}

  @day 86_400
  @default_max_bytes 256 * 1024 * 1024
  @default_source_max_bytes 64 * 1024 * 1024
  @filesystem_reserve 1024 * 1024
  @lifecycle_reserve 64 * 1024
  @wal_autocheckpoint_pages 100
  @critical_types ~w(exception worker_exit run_finished process_exit collector_health source_gap)

  @schema [
    """
    CREATE TABLE IF NOT EXISTS diagnostics_entries (
      source_id TEXT NOT NULL, event_id TEXT NOT NULL, epoch TEXT NOT NULL, sequence INTEGER NOT NULL,
      ingress_digest TEXT NOT NULL, forward_digest TEXT NOT NULL, body TEXT, bytes INTEGER NOT NULL,
      priority INTEGER NOT NULL, state TEXT NOT NULL, first_seen INTEGER NOT NULL,
      due_at INTEGER NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, disposed_at INTEGER, reason TEXT,
      PRIMARY KEY (source_id, event_id), UNIQUE (source_id, epoch, sequence)
    )
    """,
    "CREATE INDEX IF NOT EXISTS diagnostics_ready ON diagnostics_entries (due_at, priority, first_seen) WHERE state = 'pending'",
    "CREATE INDEX IF NOT EXISTS diagnostics_bodies ON diagnostics_entries (source_id, bytes, priority) WHERE bytes > 0",
    """
    CREATE TABLE IF NOT EXISTS diagnostics_sealed_epochs (
      source_id TEXT NOT NULL, epoch TEXT NOT NULL, sealed_at INTEGER NOT NULL,
      PRIMARY KEY (source_id, epoch)
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS diagnostics_closed_epochs (
      source_id TEXT NOT NULL, epoch TEXT NOT NULL, closed_at INTEGER NOT NULL,
      confirmed INTEGER NOT NULL DEFAULT 0, expired INTEGER NOT NULL DEFAULT 0,
      dead_letter INTEGER NOT NULL DEFAULT 0, retry_at INTEGER NOT NULL DEFAULT 0,
      PRIMARY KEY (source_id, epoch)
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS diagnostics_epoch_confirmations (
      source_id TEXT NOT NULL, epoch TEXT NOT NULL, confirmed_at INTEGER NOT NULL,
      PRIMARY KEY (source_id, epoch)
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS diagnostics_epoch_ranges (
      source_id TEXT NOT NULL, family TEXT NOT NULL, first INTEGER NOT NULL, last INTEGER NOT NULL,
      confirmed INTEGER NOT NULL, expired INTEGER NOT NULL, dead_letter INTEGER NOT NULL,
      PRIMARY KEY (source_id, family, first)
    )
    """
  ]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  def ingest(server, source, batch_id, entries),
    do: GenServer.call(server, {:ingest, source, batch_id, entries}, :infinity)

  def ready(server, limit), do: GenServer.call(server, {:ready, limit})

  def settle(server, source_id, dispositions),
    do: GenServer.call(server, {:settle, source_id, dispositions})

  def maintain(server), do: GenServer.call(server, :maintain)

  def close_epoch(server, source_id, epoch),
    do: GenServer.call(server, {:close, source_id, epoch})

  def closing_epochs(server), do: GenServer.call(server, :closing_epochs)

  def confirm_epoch(server, source_id, epoch),
    do: GenServer.call(server, {:confirm_epoch, source_id, epoch})

  def defer_epoch(server, source_id, epoch),
    do: GenServer.call(server, {:defer_epoch, source_id, epoch})

  def storage_health(server, source_id \\ nil),
    do: GenServer.call(server, {:storage_health, source_id})

  @doc false
  def collector_disposition(server, source_id, event_id, epoch, sequence),
    do: GenServer.call(server, {:collector_disposition, source_id, event_id, epoch, sequence})

  def health(server, source_id \\ nil, timeout \\ 250),
    do: GenServer.call(server, {:health, source_id}, timeout)

  def seal_epoch(server, source_id, epoch), do: GenServer.call(server, {:seal, source_id, epoch})
  def dead_letters(server, source_id), do: GenServer.call(server, {:dead_letters, source_id})

  def requeue(server, source_id, event_id),
    do: GenServer.call(server, {:requeue, source_id, event_id})

  @impl true
  def init(opts) do
    path = Keyword.fetch!(opts, :path)
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)
    disk_max_bytes = Keyword.get(opts, :disk_max_bytes, max(max_bytes, 8 * @filesystem_reserve))

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.touch(path),
         :ok <- File.chmod(path, 0o600),
         {:ok, db} <- Turso.start_link(database: path, pool_size: 1),
         :ok <- configure(db, disk_max_bytes) do
      {:ok,
       %{
         db: db,
         path: path,
         max_bytes: max_bytes,
         source_max_bytes: Keyword.get(opts, :source_max_bytes, @default_source_max_bytes),
         disk_max_bytes: disk_max_bytes,
         max_age: Keyword.get(opts, :max_age_seconds, 7 * @day),
         clock: Keyword.get(opts, :clock, fn -> System.system_time(:second) end),
         redact: Keyword.get(opts, :redact, &Redaction.project/1),
         maintenance_hook: Keyword.get(opts, :maintenance_hook, fn _ -> :ok end),
         last_rejection: nil
       }}
    else
      {:error, _} -> {:stop, :diagnostics_storage_unavailable}
    end
  end

  @impl true
  def handle_call({:ingest, source, batch_id, entries}, _from, state) do
    _ = checkpoint_if_needed(state)
    receipts = Enum.map(entries, &ingest_entry(state, source, &1))
    rejected = Enum.find(receipts, &(&1["status"] == "retryable_rejection"))
    state = if rejected, do: %{state | last_rejection: rejected["reason"]}, else: state
    {:reply, Receipt.response(:local, batch_id, receipts), state}
  end

  def handle_call({:ready, limit}, _from, state) when is_integer(limit) and limit in 1..100 do
    sql = """
    SELECT source_id, event_id, forward_digest, body, attempts FROM diagnostics_entries
    WHERE state = 'pending' AND due_at <= ? AND source_id = (
      SELECT source_id FROM diagnostics_entries WHERE state = 'pending' AND due_at <= ?
      ORDER BY priority DESC, due_at, first_seen, source_id, event_id LIMIT 1
    ) ORDER BY priority DESC, due_at, first_seen, event_id LIMIT ?
    """

    now = state.clock.()
    {:reply, query(state.db, sql, [now, now, limit]), state}
  end

  def handle_call({:collector_disposition, source_id, event_id, epoch, sequence}, _from, state) do
    result =
      case query(
             state.db,
             "SELECT epoch, sequence, state FROM diagnostics_entries WHERE source_id = ? AND event_id = ?",
             [source_id, event_id]
           ) do
        {:ok, [%{"epoch" => ^epoch, "sequence" => ^sequence, "state" => disposition}]}
        when disposition in ~w(pending confirmed) ->
          {:settled, :ok}

        {:ok, [%{"epoch" => ^epoch, "sequence" => ^sequence, "state" => disposition}]}
        when disposition in ~w(expired dead_letter) ->
          {:settled, {:terminal_loss, disposition}}

        {:ok, []} ->
          :unknown

        {:ok, [_]} ->
          {:error, :identity_conflict}

        _ ->
          {:error, :persistence_unavailable}
      end

    {:reply, result, state}
  end

  def handle_call({:settle, source_id, dispositions}, _from, state) do
    result =
      transact(state.db, fn conn ->
        now = state.clock.()
        Enum.each(dispositions, &apply_disposition(conn, source_id, &1, now))
        prune_retired(conn, state, now)
      end)

    {:reply, result, state}
  end

  def handle_call(:maintain, _from, state) do
    result =
      transact(state.db, fn conn ->
        now = state.clock.()

        rows!(
          conn,
          """
          UPDATE diagnostics_entries SET state = 'expired', disposed_at = ?, reason = 'maximum_pending_age'
          WHERE rowid IN (SELECT rowid FROM diagnostics_entries WHERE state = 'pending' AND first_seen <= ? LIMIT 100)
          """,
          [now, now - state.max_age]
        )

        prune_retired(conn, state, now)
        reclaim_sealed(conn, state)
      end)

    with {:ok, :ok} <- result,
         {:ok, _rows} <- query(state.db, "PRAGMA wal_checkpoint(TRUNCATE)") do
      {:reply, result, state}
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:health, source_id}, _from, state) do
    result =
      query(
        state.db,
        """
        SELECT state, count(*) AS count, COALESCE(sum(bytes), 0) AS bytes,
               min(first_seen) AS oldest, max(disposed_at) AS last_disposition
        FROM diagnostics_entries WHERE (? IS NULL OR source_id = ?) GROUP BY state
        """,
        [source_id, source_id]
      )

    {:reply, result, state}
  end

  def handle_call({:storage_health, source_id}, _from, state) do
    result =
      with {:ok, [entries]} <-
             query(
               state.db,
               """
               SELECT count(*) AS retained_credentials, COALESCE(sum(bytes), 0) AS body_bytes
               FROM diagnostics_entries WHERE (? IS NULL OR source_id = ?)
               """,
               [source_id, source_id]
             ),
           {:ok, [epochs]} <-
             query(
               state.db,
               """
               SELECT count(*) AS closed_epochs, COALESCE(sum(confirmed), 0) AS reclaimed_confirmed,
                      COALESCE(sum(expired), 0) AS reclaimed_expired, COALESCE(sum(dead_letter), 0) AS reclaimed_dead_letter
               FROM diagnostics_closed_epochs WHERE (? IS NULL OR source_id = ?)
               """,
               [source_id, source_id]
             ),
           {:ok, [sealed]} <-
             query(
               state.db,
               "SELECT count(*) AS sealed_epochs FROM diagnostics_sealed_epochs WHERE (? IS NULL OR source_id = ?)",
               [source_id, source_id]
             ),
           {:ok, [remote]} <-
             query(
               state.db,
               "SELECT count(*) AS remote_confirmed_epochs FROM diagnostics_epoch_confirmations WHERE (? IS NULL OR source_id = ?)",
               [source_id, source_id]
             ),
           {:ok, [ranges]} <-
             query(
               state.db,
               """
               SELECT count(*) AS compact_ranges, COALESCE(sum(last - first + 1), 0) AS compacted_epochs,
                      COALESCE(sum(confirmed), 0) AS reclaimed_confirmed,
                      COALESCE(sum(expired), 0) AS reclaimed_expired,
                      COALESCE(sum(dead_letter), 0) AS reclaimed_dead_letter
               FROM diagnostics_epoch_ranges WHERE (? IS NULL OR source_id = ?)
               """,
               [source_id, source_id]
             ) do
        {:ok,
         entries
         |> Map.merge(epochs)
         |> Map.merge(sealed)
         |> Map.merge(remote)
         |> Map.merge(ranges, fn _key, a, b -> a + b end)
         |> Map.update!("closed_epochs", &(&1 + ranges["compacted_epochs"]))
         |> Map.update!("sealed_epochs", &(&1 + ranges["compacted_epochs"]))
         |> Map.update!("remote_confirmed_epochs", &(&1 + ranges["compacted_epochs"]))
         |> Map.merge(%{
           "disk_bytes" => disk_bytes(state.path),
           "disk_max_bytes" => state.disk_max_bytes,
           "last_rejection" => state.last_rejection
         })}
      end

    {:reply, result, state}
  end

  def handle_call({:close, source_id, epoch}, _from, state) do
    _ = checkpoint_if_needed(state)

    result =
      if Envelope.id?(source_id) and Envelope.id?(epoch) do
        update_epoch(state.db, source_id, epoch, fn conn ->
          if rows!(
               conn,
               """
               SELECT 1 FROM diagnostics_entries WHERE source_id = ? AND epoch = ? UNION ALL
               SELECT 1 FROM diagnostics_closed_epochs WHERE source_id = ? AND epoch = ? LIMIT 1
               """,
               [source_id, epoch, source_id, epoch]
             ) == [],
             do: DBConnection.rollback(conn, :unknown_epoch)

          assert_lifecycle_capacity(conn, state)

          rows!(
            conn,
            "INSERT OR IGNORE INTO diagnostics_closed_epochs (source_id, epoch, closed_at) VALUES (?, ?, ?)",
            [source_id, epoch, state.clock.()]
          )

          :ok
        end)
      else
        {:error, :invalid_epoch}
      end

    {:reply, result, state}
  end

  def handle_call(:closing_epochs, _from, state) do
    result =
      query(
        state.db,
        """
        SELECT c.source_id, c.epoch FROM diagnostics_closed_epochs c
        WHERE NOT EXISTS (SELECT 1 FROM diagnostics_epoch_confirmations s WHERE s.source_id = c.source_id AND s.epoch = c.epoch)
          AND NOT EXISTS (SELECT 1 FROM diagnostics_entries e WHERE e.source_id = c.source_id AND e.epoch = c.epoch AND e.state = 'pending')
          AND c.retry_at <= ?
        ORDER BY c.retry_at, c.closed_at, c.source_id, c.epoch LIMIT 10
        """,
        [state.clock.()]
      )

    {:reply, result, state}
  end

  def handle_call({:defer_epoch, source_id, epoch}, _from, state) do
    result =
      transact(state.db, fn conn ->
        rows!(
          conn,
          "UPDATE diagnostics_closed_epochs SET retry_at = ? WHERE source_id = ? AND epoch = ?",
          [state.clock.() + 60, source_id, epoch]
        )

        :ok
      end)

    {:reply, result, state}
  end

  def handle_call({:confirm_epoch, source_id, epoch}, _from, state) do
    result =
      update_epoch(state.db, source_id, epoch, fn conn ->
        assert_empty(
          conn,
          "SELECT 1 FROM diagnostics_entries WHERE source_id = ? AND epoch = ? AND state = 'pending' LIMIT 1",
          [source_id, epoch],
          :delivery_pending
        )

        if rows!(
             conn,
             "SELECT 1 FROM diagnostics_closed_epochs WHERE source_id = ? AND epoch = ?",
             [source_id, epoch]
           ) == [],
           do: DBConnection.rollback(conn, :producer_not_closed)

        rows!(conn, "INSERT OR IGNORE INTO diagnostics_sealed_epochs VALUES (?, ?, ?)", [
          source_id,
          epoch,
          state.clock.()
        ])

        rows!(conn, "INSERT OR IGNORE INTO diagnostics_epoch_confirmations VALUES (?, ?, ?)", [
          source_id,
          epoch,
          state.clock.()
        ])

        :ok
      end)

    {:reply, result, state}
  end

  def handle_call({:seal, source_id, epoch}, _from, state) do
    result =
      update_epoch(state.db, source_id, epoch, fn conn ->
        if rows!(
             conn,
             "SELECT 1 FROM diagnostics_entries WHERE source_id = ? AND epoch = ? AND state = 'pending' LIMIT 1",
             [source_id, epoch]
           ) == [] do
          rows!(
            conn,
            "INSERT OR IGNORE INTO diagnostics_closed_epochs (source_id, epoch, closed_at) VALUES (?, ?, ?)",
            [source_id, epoch, state.clock.()]
          )

          rows!(conn, "INSERT OR IGNORE INTO diagnostics_sealed_epochs VALUES (?, ?, ?)", [
            source_id,
            epoch,
            state.clock.()
          ])

          :ok
        else
          DBConnection.rollback(conn, :delivery_pending)
        end
      end)

    {:reply, result, state}
  end

  def handle_call({:dead_letters, source_id}, _from, state) do
    sql = """
    SELECT event_id, epoch, state, reason, attempts, first_seen, disposed_at, bytes
    FROM diagnostics_entries WHERE source_id = ? AND state IN ('dead_letter', 'expired')
    ORDER BY disposed_at DESC, event_id LIMIT 50
    """

    {:reply, query(state.db, sql, [source_id]), state}
  end

  def handle_call({:requeue, source_id, event_id}, _from, state) do
    result =
      transact(state.db, fn conn ->
        now = state.clock.()

        case rows!(
               conn,
               """
               SELECT epoch FROM diagnostics_entries
               WHERE source_id = ? AND event_id = ? AND state = 'dead_letter'
                 AND body IS NOT NULL AND first_seen > ?
               """,
               [source_id, event_id, now - state.max_age]
             ) do
          [%{"epoch" => epoch}] ->
            assert_empty(
              conn,
              "SELECT 1 FROM diagnostics_sealed_epochs WHERE source_id = ? AND epoch = ?",
              [source_id, epoch],
              :epoch_sealed
            )

            assert_empty(
              conn,
              "SELECT 1 FROM diagnostics_closed_epochs WHERE source_id = ? AND epoch = ?",
              [source_id, epoch],
              :epoch_closed
            )

            rows!(
              conn,
              """
              UPDATE diagnostics_entries SET state = 'pending', due_at = ?, reason = 'operator_requeue', disposed_at = NULL
              WHERE source_id = ? AND event_id = ?
              """,
              [now, source_id, event_id]
            )

            :ok

          [] ->
            DBConnection.rollback(conn, :not_recoverable)
        end
      end)

    {:reply, result, state}
  end

  defp ingest_entry(state, %{id: source_id} = source, entry) do
    with {:ok, %{"source_id" => ^source_id} = event, _, digest} <- Receipt.validate_entry(entry),
         true <- permits?(event, source),
         {:ok, status} <- transact(state.db, &store(&1, state, source, event, digest)) do
      Receipt.result(entry, status)
    else
      {:ok, _, _, _} ->
        Receipt.result(entry, "permanent_rejection", :unauthorized_source)

      false ->
        Receipt.result(entry, "permanent_rejection", :unauthorized_source)

      {:error, :unsupported_schema} ->
        Receipt.result(entry, "unsupported_schema")

      {:error, reason} when reason in [:identity_conflict, :source_sequence_conflict] ->
        Receipt.result(entry, "identity_conflict", reason)

      {:error, reason}
      when reason in [:quota_exceeded, :disk_capacity, :persistence_unavailable] ->
        Receipt.result(entry, "retryable_rejection", reason)

      {:error, reason} ->
        Receipt.result(entry, "permanent_rejection", reason)
    end
  end

  defp permits?(event, source) do
    (not Map.get(source, :application_ingress, false) or
       get_in(event, ["quality", "origin"]) != "host") and
      event["application"] == source.application and
      match_value?(Map.get(source, :repository), get_in(event, ["version", "repository"])) and
      match_value?(Map.get(source, :service_instance), event["service_instance"])
  end

  defp match_value?(nil, _), do: true
  defp match_value?(expected, actual), do: expected == actual

  defp store(conn, state, source, event, digest) do
    sql =
      "SELECT ingress_digest, state FROM diagnostics_entries WHERE source_id = ? AND event_id = ?"

    case rows!(conn, sql, [source.id, event["event_id"]]) do
      [%{"ingress_digest" => ^digest, "state" => "expired"}] ->
        DBConnection.rollback(conn, :expired)

      [%{"ingress_digest" => ^digest, "state" => "dead_letter"}] ->
        DBConnection.rollback(conn, :dead_letter)

      [%{"ingress_digest" => ^digest}] ->
        "duplicate"

      [_other] ->
        DBConnection.rollback(conn, :identity_conflict)

      [] ->
        store_new(conn, state, source, event, digest)
    end
  end

  defp store_new(conn, state, source, event, digest) do
    epoch = event["producer_epoch"]
    sequence = event["source_sequence"]

    if compacted?(conn, source.id, epoch), do: DBConnection.rollback(conn, :epoch_sealed)

    assert_empty(
      conn,
      "SELECT 1 FROM diagnostics_sealed_epochs WHERE source_id = ? AND epoch = ?",
      [source.id, epoch],
      :epoch_sealed
    )

    assert_empty(
      conn,
      "SELECT 1 FROM diagnostics_closed_epochs WHERE source_id = ? AND epoch = ?",
      [source.id, epoch],
      :epoch_closed
    )

    assert_empty(
      conn,
      "SELECT 1 FROM diagnostics_entries WHERE source_id = ? AND epoch = ? AND sequence = ?",
      [source.id, epoch, sequence],
      :source_sequence_conflict
    )

    case event |> state.redact.() |> Envelope.seal() do
      {:ok, bytes, forward_digest} ->
        now = state.clock.()
        size = byte_size(bytes)

        priority =
          if Map.get(source, :critical, false) and event["event_type"] in @critical_types,
            do: 1,
            else: 0

        assert_capacity(conn, state, source.id, size, priority)

        rows!(
          conn,
          """
          INSERT INTO diagnostics_entries
          (source_id, event_id, epoch, sequence, ingress_digest, forward_digest, body, bytes, priority, state, first_seen, due_at)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', ?, ?)
          """,
          [
            source.id,
            event["event_id"],
            epoch,
            sequence,
            digest,
            forward_digest,
            bytes,
            size,
            priority,
            now,
            now
          ]
        )

        "stored"

      {:error, reason} ->
        DBConnection.rollback(conn, reason)
    end
  end

  defp assert_capacity(conn, state, source_id, size, priority) do
    [used] =
      rows!(
        conn,
        """
        SELECT COALESCE(sum(bytes), 0) AS total,
               COALESCE(sum(CASE WHEN priority = 0 THEN bytes ELSE 0 END), 0) AS ordinary,
               COALESCE(sum(CASE WHEN source_id = ? THEN bytes ELSE 0 END), 0) AS source
        FROM diagnostics_entries WHERE bytes > 0
        """,
        [source_id]
      )

    cond do
      used["total"] + size > state.max_bytes or used["source"] + size > state.source_max_bytes ->
        DBConnection.rollback(conn, :quota_exceeded)

      priority == 0 and used["ordinary"] + size > div(state.max_bytes * 3, 4) ->
        DBConnection.rollback(conn, :quota_exceeded)

      disk_bytes(state.path) + admission_headroom(conn, size) > state.disk_max_bytes ->
        DBConnection.rollback(conn, :disk_capacity)

      true ->
        :ok
    end
  end

  defp admission_headroom(conn, size) do
    {growth, page_size} = allocation(conn, size)

    # The database has already allocated reusable pages on disk. An insert using
    # them only needs room for WAL frames and control writes, even in an older
    # database whose high-water mark approaches max_page_count.
    wal_reserve =
      if growth == 0 do
        (@wal_autocheckpoint_pages + 32) * (page_size + 24) + 2 * size
      else
        @filesystem_reserve
      end

    growth + wal_reserve + @lifecycle_reserve
  end

  defp allocation(conn, size) do
    [%{"freelist_count" => pages}] = rows!(conn, "PRAGMA freelist_count", [])
    [%{"page_size" => page_size}] = rows!(conn, "PRAGMA page_size", [])
    {max(0, size + 4 * page_size - pages * page_size), page_size}
  end

  defp checkpoint_if_needed(state) do
    if disk_bytes(state.path) + 2 * @filesystem_reserve >= state.disk_max_bytes,
      do: query(state.db, "PRAGMA wal_checkpoint(TRUNCATE)"),
      else: :ok
  end

  defp assert_lifecycle_capacity(conn, state) do
    {growth, _page_size} = allocation(conn, 512)

    if disk_bytes(state.path) + growth + @lifecycle_reserve >
         state.disk_max_bytes,
       do: DBConnection.rollback(conn, :disk_capacity)
  end

  defp disk_bytes(path) do
    Enum.reduce([path, path <> "-wal", path <> "-shm"], 0, fn file, total ->
      case File.stat(file) do
        {:ok, %{size: size}} ->
          total + size

        {:error, :enoent} ->
          total

        {:error, reason} ->
          raise File.Error, reason: reason, action: "stat diagnostics spool", path: file
      end
    end)
  end

  defp assert_empty(conn, sql, parameters, reason) do
    if rows!(conn, sql, parameters) != [], do: DBConnection.rollback(conn, reason)
  end

  defp apply_disposition(conn, source_id, {id, digest, {:ack, status}}, now)
       when status in ~w(stored duplicate) do
    rows!(
      conn,
      """
      UPDATE diagnostics_entries SET state = 'confirmed', body = NULL, bytes = 0, disposed_at = ?, reason = ?
      WHERE source_id = ? AND event_id = ? AND forward_digest = ? AND state = 'pending'
      """,
      [now, status, source_id, id, digest]
    )
  end

  defp apply_disposition(conn, source_id, {id, digest, {:dead_letter, reason}}, now) do
    rows!(
      conn,
      """
      UPDATE diagnostics_entries SET state = 'dead_letter', disposed_at = ?, reason = ?
      WHERE source_id = ? AND event_id = ? AND forward_digest = ? AND state = 'pending'
      """,
      [now, reason, source_id, id, digest]
    )
  end

  defp apply_disposition(conn, source_id, {id, digest, {:retry, delay_seconds, reason}}, now) do
    rows!(
      conn,
      """
      UPDATE diagnostics_entries SET due_at = ?, attempts = attempts + 1, reason = ?
      WHERE source_id = ? AND event_id = ? AND forward_digest = ? AND state = 'pending'
      """,
      [now + delay_seconds, reason, source_id, id, digest]
    )
  end

  defp prune_retired(conn, state, now) do
    rows!(
      conn,
      """
      UPDATE diagnostics_entries SET body = NULL, bytes = 0 WHERE bytes > 0 AND state IN ('dead_letter', 'expired')
      AND (disposed_at <= ? OR rowid IN (
        SELECT rowid FROM (
          SELECT rowid, SUM(bytes) OVER (ORDER BY disposed_at DESC, rowid DESC) AS retained
          FROM diagnostics_entries WHERE bytes > 0 AND state IN ('dead_letter', 'expired')
        ) WHERE retained > ?
      ))
      """,
      [now - 7 * @day, div(state.max_bytes, 10)]
    )

    :ok
  end

  defp reclaim_sealed(conn, state) do
    retired = """
    SELECT rowid, source_id, epoch, state FROM diagnostics_entries
    WHERE state IN ('confirmed', 'expired', 'dead_letter') AND EXISTS (
      SELECT 1 FROM diagnostics_epoch_confirmations s
      WHERE s.source_id = diagnostics_entries.source_id AND s.epoch = diagnostics_entries.epoch
    ) ORDER BY rowid LIMIT 1000
    """

    groups = Enum.group_by(rows!(conn, retired, []), &{&1["source_id"], &1["epoch"]})

    Enum.each(groups, fn {{source, epoch}, rows} ->
      counts = Enum.frequencies_by(rows, & &1["state"])

      rows!(
        conn,
        """
        UPDATE diagnostics_closed_epochs SET confirmed = confirmed + ?, expired = expired + ?, dead_letter = dead_letter + ?
        WHERE source_id = ? AND epoch = ?
        """,
        [
          counts["confirmed"] || 0,
          counts["expired"] || 0,
          counts["dead_letter"] || 0,
          source,
          epoch
        ]
      )
    end)

    state.maintenance_hook.(:summarized)

    rows!(
      conn,
      "DELETE FROM diagnostics_entries WHERE rowid IN (SELECT rowid FROM (#{retired}))",
      []
    )

    Enum.each(Map.keys(groups), fn {source, epoch} -> compact_epoch(conn, source, epoch) end)
    :ok
  end

  defp update_epoch(db, source, epoch, fun) do
    transact(db, fn conn ->
      if compacted?(conn, source, epoch), do: :ok, else: fun.(conn)
    end)
  end

  defp compacted?(conn, source, epoch) do
    case ProducerEpoch.parse(epoch) do
      {family, ordinal} ->
        rows!(
          conn,
          "SELECT 1 FROM diagnostics_epoch_ranges WHERE source_id = ? AND family = ? AND first <= ? AND last >= ? LIMIT 1",
          [source, family, ordinal, ordinal]
        ) != []

      nil ->
        false
    end
  end

  defp compact_epoch(conn, source, epoch) do
    # Only epochs with an authenticated remote confirmation reach reclamation.
    with {family, ordinal} <- ProducerEpoch.parse(epoch),
         [] <-
           rows!(
             conn,
             "SELECT 1 FROM diagnostics_entries WHERE source_id = ? AND epoch = ? LIMIT 1",
             [source, epoch]
           ) do
      [current] =
        rows!(
          conn,
          "SELECT confirmed, expired, dead_letter FROM diagnostics_closed_epochs WHERE source_id = ? AND epoch = ?",
          [source, epoch]
        )

      neighbors =
        rows!(
          conn,
          """
          SELECT first, last, confirmed, expired, dead_letter FROM diagnostics_epoch_ranges
          WHERE source_id = ? AND family = ? AND (last = ? OR first = ?)
          """,
          [source, family, ordinal - 1, ordinal + 1]
        )

      merged =
        Enum.reduce(
          neighbors,
          Map.merge(current, %{"first" => ordinal, "last" => ordinal}),
          fn neighbor, acc ->
            Map.merge(acc, neighbor, fn
              "first", a, b -> min(a, b)
              "last", a, b -> max(a, b)
              _count, a, b -> a + b
            end)
          end
        )

      rows!(
        conn,
        "DELETE FROM diagnostics_epoch_ranges WHERE source_id = ? AND family = ? AND (last = ? OR first = ?)",
        [source, family, ordinal - 1, ordinal + 1]
      )

      rows!(
        conn,
        "INSERT INTO diagnostics_epoch_ranges (source_id, family, first, last, confirmed, expired, dead_letter) VALUES (?, ?, ?, ?, ?, ?, ?)",
        [
          source,
          family | Enum.map(~w(first last confirmed expired dead_letter), &Map.fetch!(merged, &1))
        ]
      )

      for table <-
            ~w(diagnostics_closed_epochs diagnostics_sealed_epochs diagnostics_epoch_confirmations) do
        rows!(conn, "DELETE FROM #{table} WHERE source_id = ? AND epoch = ?", [source, epoch])
      end
    end
  end

  defp configure(db, disk_max_bytes) do
    with {:ok, [%{"journal_mode" => "wal"}]} <- query(db, "PRAGMA journal_mode=WAL"),
         {:ok, _} <- query(db, "PRAGMA synchronous=FULL"),
         {:ok, [%{"synchronous" => 2}]} <- query(db, "PRAGMA synchronous"),
         {:ok, [%{"page_size" => page_size}]} <- query(db, "PRAGMA page_size"),
         # Leave a small part of the original reserve available to upgrade a
         # full legacy database and record closure before any pages are freed.
         pages =
           max(1, div(disk_max_bytes - @filesystem_reserve + @lifecycle_reserve, page_size)),
         {:ok, [%{"max_page_count" => ^pages}]} <- query(db, "PRAGMA max_page_count=#{pages}"),
         {:ok, _} <- query(db, "PRAGMA wal_autocheckpoint=#{@wal_autocheckpoint_pages}") do
      result =
        Enum.reduce_while(@schema, :ok, fn statement, :ok ->
          case query(db, statement) do
            {:ok, _} -> {:cont, :ok}
            {:error, _} = error -> {:halt, error}
          end
        end)

      with :ok <- result,
           {:ok, _} <-
             query(
               db,
               """
               INSERT OR IGNORE INTO diagnostics_closed_epochs (source_id, epoch, closed_at)
               SELECT source_id, epoch, sealed_at FROM diagnostics_sealed_epochs
               """
             ) do
        :ok
      end
    else
      _ -> {:error, :storage_configuration_failed}
    end
  end

  defp transact(db, fun) do
    case DBConnection.transaction(db, fun) do
      {:error, reason} when not is_atom(reason) -> {:error, :persistence_unavailable}
      result -> result
    end
  rescue
    _error in [Turso.Error, DBConnection.ConnectionError, File.Error] ->
      {:error, :persistence_unavailable}
  end

  defp rows!(conn, sql, params) do
    case query(conn, sql, params) do
      {:ok, rows} -> rows
      {:error, reason} -> DBConnection.rollback(conn, reason)
    end
  end

  defp query(db, sql, params \\ []) do
    case Turso.query(db, sql, params) do
      {:ok, %Turso.Result{rows: rows}} -> {:ok, rows}
      {:error, _error} -> {:error, :persistence_unavailable}
    end
  end
end
