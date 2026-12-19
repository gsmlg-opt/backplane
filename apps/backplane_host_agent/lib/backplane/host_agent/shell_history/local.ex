defmodule Backplane.HostAgent.ShellHistory.Local do
  @moduledoc """
  Durable, filtered shell history in a dedicated `Memory.Store` database.

  Callers filter commands before calling this module. Only locally recorded
  events explicitly marked `sync: true` enter the outbox. Pulled events never
  enter it. Tombstones and pruned event identities are retained to prevent a
  delayed revision from recreating removed content; the identity budget therefore
  applies to those markers as well as searchable events.
  """

  alias Backplane.HostAgent.Memory.Store
  alias Turso.Result

  @max_integer 9_007_199_254_740_991
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
  @manifest_keys ~w(version source_id generation position shell record_count boundary_bytes boundary_sha256)
  @event_keys ~w(event_id host_id revision shell session_id seq source command cwd repo occurred_at duration_ms exit_code)
  @statuses ~w(accepted duplicate deleted stale rejected)
  @tables ~w(shell_history_state shell_history_events shell_history_outbox shell_history_imports)

  @schema [
    """
    CREATE TABLE IF NOT EXISTS shell_history_state (
      id INTEGER PRIMARY KEY CHECK (id = 1), host_id TEXT NOT NULL, account TEXT NOT NULL,
      group_id TEXT, generation INTEGER NOT NULL DEFAULT 0,
      lease_issued_at INTEGER, lease_expires_at INTEGER,
      can_push INTEGER NOT NULL DEFAULT 0, can_pull INTEGER NOT NULL DEFAULT 0,
      write_allowed INTEGER NOT NULL DEFAULT 1,
      cursor INTEGER NOT NULL DEFAULT 0, last_synced_at INTEGER,
      mirror_expires_at INTEGER,
      sync_rejected INTEGER NOT NULL DEFAULT 0,
      max_entries INTEGER NOT NULL, max_bytes INTEGER NOT NULL, retention_days INTEGER NOT NULL
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS shell_history_events (
      host_id TEXT NOT NULL, event_id TEXT NOT NULL, revision INTEGER NOT NULL,
      deleted INTEGER NOT NULL DEFAULT 0, local INTEGER NOT NULL,
      sync_enabled INTEGER NOT NULL DEFAULT 0, generation INTEGER NOT NULL DEFAULT 0,
      payload TEXT, fingerprint TEXT NOT NULL,
      command TEXT, cwd TEXT, repo TEXT, shell TEXT, occurred_at INTEGER, exit_code INTEGER,
      recorded_at INTEGER NOT NULL,
      PRIMARY KEY (host_id, event_id)
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS shell_history_outbox (
      event_id TEXT PRIMARY KEY, revision INTEGER NOT NULL,
      generation INTEGER NOT NULL, added_at INTEGER NOT NULL
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS shell_history_imports (
      source_id TEXT NOT NULL, generation TEXT NOT NULL, position INTEGER NOT NULL,
      manifest TEXT NOT NULL, page_hash TEXT NOT NULL,
      PRIMARY KEY (source_id, generation)
    )
    """,
    "CREATE INDEX IF NOT EXISTS shell_history_order ON shell_history_events(occurred_at, host_id, event_id)"
  ]

  @doc "Initializes only a dedicated history database and binds its local identity."
  def init(store, opts) do
    with {:ok, config} <- config(opts) do
      store
      |> Store.transaction(fn conn ->
        existing = query!(conn, "SELECT name FROM sqlite_master WHERE type = 'table'")

        unless Enum.all?(existing, &history_table?(&1["name"])) do
          Store.rollback(conn, :not_history_database)
        end

        Enum.each(@schema, &execute!(conn, &1))

        # A pre-release mirror has no independently proven read deadline.
        # Keep its cursor and require a completed pull before displaying it.
        unless Enum.any?(
                 query!(conn, "PRAGMA table_info(shell_history_state)"),
                 &(&1["name"] == "mirror_expires_at")
               ) do
          execute!(conn, "ALTER TABLE shell_history_state ADD COLUMN mirror_expires_at INTEGER")
        end

        case one(conn, "SELECT * FROM shell_history_state WHERE id = 1") do
          nil ->
            execute!(
              conn,
              "INSERT INTO shell_history_state(id, host_id, account, max_entries, max_bytes, retention_days) VALUES (1, ?, ?, ?, ?, ?)",
              config
            )

          state ->
            [host_id, account, max_entries, max_bytes, retention_days] = config

            unless state["host_id"] == host_id and state["account"] == account,
              do: Store.rollback(conn, :identity_mismatch)

            execute!(
              conn,
              "UPDATE shell_history_state SET max_entries = ?, max_bytes = ?, retention_days = ? WHERE id = 1",
              [max_entries, max_bytes, retention_days]
            )
        end

        if Keyword.get(opts, :sync) == false, do: revoke!(conn)
        :ok
      end)
      |> unwrap_ok()
    end
  end

  @doc "Persists one already-filtered local event. Sharing defaults to false."
  def record(store, event, opts \\ []) do
    transaction(store, opts, fn conn ->
      state = current!(conn, opts)
      {event, _changed?} = record!(conn, state, event, opts)
      prune!(conn, state, now(opts))
      capacity!(conn, state)
      event
    end)
  end

  @doc "Searches literal, case-sensitive command fragments without executing them."
  def search(store, query, filters \\ %{}, opts \\ []) do
    with {:ok, clauses, params, limit} <- search_filters(query, filters) do
      transaction(store, opts, fn conn ->
        state = current!(conn, opts)
        prune!(conn, state, now(opts))

        visibility =
          if readable?(state),
            do: "(local = 1 OR generation = #{state["generation"]})",
            else: "local = 1"

        where = Enum.join(["deleted = 0", "payload IS NOT NULL", visibility | clauses], " AND ")

        rows =
          query!(
            conn,
            "SELECT * FROM shell_history_events WHERE #{where} ORDER BY (occurred_at IS NULL), occurred_at DESC, host_id ASC, event_id ASC LIMIT ?",
            params ++ [limit + 1]
          )

        page = Enum.take(rows, limit)

        %{
          "events" => Enum.map(page, &decode(&1["payload"])),
          "next_cursor" => if(length(rows) > limit, do: cursor(List.last(page))),
          "sync_cursor" => state["cursor"],
          "last_synced_at" => state["last_synced_at"],
          "remote_available" => readable?(state)
        }
      end)
    end
  end

  @doc "Creates an irreversible tombstone for a local-origin event."
  def delete(store, event_id, opts \\ []) do
    transaction(store, opts, fn conn ->
      state = current!(conn, opts)
      event_id = event_id!(conn, event_id)
      existing = event_row(conn, state["host_id"], event_id)

      if is_nil(existing) and
           one(conn, "SELECT event_id FROM shell_history_events WHERE event_id = ? LIMIT 1", [
             event_id
           ]),
         do: Store.rollback(conn, :not_origin)

      revision =
        case existing do
          %{"deleted" => 1, "revision" => revision} -> revision
          %{"revision" => revision} -> revision + 1
          nil -> 1
        end

      event = tombstone(state["host_id"], event_id, revision)
      # Never export the ID of a private event or an unknown local deletion.
      # Regranting retires queued bodies but must still allow a deliberate
      # deletion of an event that may already be present at the gateway.
      shared = existing != nil and (existing["sync_enabled"] == 1 or existing["generation"] > 0)
      sync = shared and Keyword.get(opts, :sync, existing["sync_enabled"] == 1)
      {share, generation} = sharing(state, nil, sync, now(opts))
      ensure_room!(conn, state, existing)
      put!(conn, event, existing, 1, share, generation, now(opts))
      queue!(conn, event, share, generation, now(opts))
      event
    end)
  end

  @doc "Commits filtered import events and the approved source boundary together."
  def import_page(store, manifest, events, opts \\ []) do
    with {:ok, manifest} <- normalize_manifest(manifest),
         true <- is_list(events) and length(events) <= 100 do
      transaction(store, opts, fn conn ->
        state = current!(conn, opts)
        existing = import_row(conn, manifest["source_id"], manifest["generation"])
        hash = fingerprint({manifest, events})
        validate_import!(conn, existing, manifest, hash)

        if existing && existing["position"] >= manifest["position"] do
          %{
            "manifest" => decode(existing["manifest"]),
            "inserted" => 0,
            "duplicates" => length(events)
          }
        else
          changed =
            Enum.count(events, fn event ->
              unless is_map(event) and event["source"] == "import",
                do: Store.rollback(conn, :invalid_import_event)

              {_event, changed?} = record!(conn, state, Map.put_new(event, "revision", 1), opts)
              changed?
            end)

          if is_nil(existing) and
               count(conn, "shell_history_imports") >= min(state["max_entries"], 1_000),
             do: Store.rollback(conn, :capacity)

          execute!(
            conn,
            "INSERT INTO shell_history_imports(source_id, generation, position, manifest, page_hash) VALUES (?, ?, ?, ?, ?) ON CONFLICT(source_id, generation) DO UPDATE SET position = excluded.position, manifest = excluded.manifest, page_hash = excluded.page_hash",
            [
              manifest["source_id"],
              manifest["generation"],
              manifest["position"],
              encode(manifest),
              hash
            ]
          )

          prune!(conn, state, now(opts))
          capacity!(conn, state)

          %{
            "manifest" => manifest,
            "inserted" => changed,
            "duplicates" => length(events) - changed
          }
        end
      end)
    else
      _ -> {:error, :invalid_import_page}
    end
  end

  def manifest(store, source_id, generation) do
    Store.transaction(store, fn conn ->
      case import_row(conn, source_id, generation) do
        nil -> Store.rollback(conn, :not_found)
        row -> decode(row["manifest"])
      end
    end)
  end

  @doc "Renews a server-issued lease; a new generation retires the previous queue."
  def authorize(store, grant, opts \\ []) do
    with :ok <- valid_grant(grant) do
      transaction(store, opts, fn conn ->
        state = current!(conn, opts)
        generation = grant["generation"]
        group_id = grant["group_id"]

        if generation < state["generation"] or
             (generation == state["generation"] and group_id != state["group_id"]),
           do: Store.rollback(conn, :stale_generation)

        if state["generation"] > 0 and generation != state["generation"], do: retire!(conn)

        if state["generation"] == 0 and grant["push"] do
          execute!(conn, "UPDATE shell_history_outbox SET generation = ? WHERE generation = 0", [
            generation
          ])

          execute!(
            conn,
            "UPDATE shell_history_events SET generation = ? WHERE local = 1 AND sync_enabled = 1 AND generation = 0",
            [generation]
          )
        end

        unless grant["push"], do: retire_queue!(conn)
        unless grant["pull"], do: clear_mirror!(conn)

        issued = now(opts)
        expires = issued + grant["lease_seconds"]

        execute!(
          conn,
          "UPDATE shell_history_state SET group_id = ?, generation = ?, lease_issued_at = ?, lease_expires_at = ?, mirror_expires_at = min(mirror_expires_at, ?), can_push = ?, can_pull = ?, write_allowed = ? WHERE id = 1",
          [
            group_id,
            generation,
            issued,
            expires,
            expires,
            bool(grant["push"]),
            bool(grant["pull"]),
            bool(grant["push"])
          ]
        )

        context(state!(conn))
      end)
    end
  end

  @doc "Clears the remote mirror and retires queued sharing without removing local history."
  def revoke(store, opts \\ []) do
    store
    |> Store.transaction(fn conn ->
      state = state!(conn)

      if Keyword.get(opts, :generation, state["generation"]) == state["generation"] do
        revoke!(conn)
      end

      :ok
    end)
    |> unwrap_ok()
  end

  def expire(store, opts \\ []) do
    store
    |> Store.transaction(fn conn ->
      current!(conn, opts)
      :ok
    end)
    |> unwrap_ok()
  end

  def status(store, opts \\ []) do
    Store.transaction(store, fn conn ->
      state = current!(conn, opts)

      context(state)
      |> Map.merge(%{
        "host_id" => state["host_id"],
        "last_synced_at" => state["last_synced_at"],
        "lease_expires_at" => state["lease_expires_at"],
        "mirror_expires_at" => state["mirror_expires_at"],
        "sync_rejected" => state["sync_rejected"],
        "pending" => count(conn, "shell_history_outbox"),
        "entries" => count(conn, "shell_history_events")
      })
    end)
  end

  @doc false
  def pending(store, expected, limit \\ 50, opts \\ []) do
    transaction(store, opts, fn conn ->
      state = current!(conn, opts)
      authorize_context!(conn, state, expected, "can_push")

      query!(
        conn,
        "SELECT e.payload FROM shell_history_outbox o JOIN shell_history_events e ON e.host_id = ? AND e.event_id = o.event_id AND e.revision = o.revision WHERE o.generation = ? ORDER BY o.added_at, o.event_id LIMIT ?",
        [state["host_id"], state["generation"], clamp(limit, 50)]
      )
      |> Enum.map(&decode(&1["payload"]))
    end)
  end

  @doc false
  def acknowledge(store, results, sent, expected, opts \\ []) do
    with :ok <- valid_results(results, sent) do
      transaction(store, opts, fn conn ->
        state = current!(conn, opts)
        authorize_context!(conn, state, expected, "can_push")

        Enum.each(results, fn result ->
          row = event_row(conn, state["host_id"], result["event_id"])

          if row do
            if result["status"] == "deleted" do
              event =
                tombstone(
                  state["host_id"],
                  row["event_id"],
                  max(row["revision"], result["revision"])
                )

              put!(conn, event, row, row["local"], 0, state["generation"], now(opts))

              execute!(conn, "DELETE FROM shell_history_outbox WHERE event_id = ?", [
                row["event_id"]
              ])
            else
              if result["status"] == "rejected" and
                   one(
                     conn,
                     "SELECT event_id FROM shell_history_outbox WHERE event_id = ? AND revision = ? AND generation = ?",
                     [result["event_id"], result["revision"], state["generation"]]
                   ) do
                execute!(
                  conn,
                  "UPDATE shell_history_state SET sync_rejected = sync_rejected + 1 WHERE id = 1"
                )
              end

              execute!(
                conn,
                "DELETE FROM shell_history_outbox WHERE event_id = ? AND revision = ? AND generation = ?",
                [result["event_id"], result["revision"], state["generation"]]
              )

              if result["status"] == "rejected" and row["revision"] == result["revision"],
                do:
                  execute!(
                    conn,
                    "UPDATE shell_history_events SET sync_enabled = 0 WHERE host_id = ? AND event_id = ?",
                    [state["host_id"], row["event_id"]]
                  )
            end
          end
        end)

        prune!(conn, state, now(opts))
        length(results)
      end)
    end
  end

  @doc false
  def apply_page(store, page, expected, opts \\ []) do
    with :ok <- valid_page(page) do
      transaction(store, opts, fn conn ->
        state = current!(conn, opts)
        authorize_context!(conn, state, expected, "can_pull")
        from = expected["cursor"]

        cond do
          not is_integer(from) or from < 0 ->
            Store.rollback(conn, :invalid_cursor)

          from != state["cursor"] and page["cursor"] <= state["cursor"] ->
            context(state)

          from != state["cursor"] ->
            Store.rollback(conn, :stale_page)

          page["cursor"] < from or
              (page["cursor"] == from and (page["more"] or page["events"] != [])) ->
            Store.rollback(conn, :invalid_cursor)

          true ->
            Enum.each(page["events"], fn event -> apply_remote!(conn, state, event, opts) end)
            prune!(conn, state, now(opts))
            capacity!(conn, state)

            commit_cursor!(conn, page, now(opts))

            context(state!(conn))
        end
      end)
    end
  end

  # A successful hello renews the transport, but only the final committed
  # page proves that we caught up with deletions. Hide incomplete snapshots.
  defp commit_cursor!(conn, %{"more" => true, "cursor" => cursor}, _time) do
    execute!(
      conn,
      "UPDATE shell_history_state SET cursor = ?, mirror_expires_at = NULL WHERE id = 1",
      [cursor]
    )
  end

  defp commit_cursor!(conn, %{"more" => false, "cursor" => cursor}, time) do
    execute!(
      conn,
      "UPDATE shell_history_state SET cursor = ?, last_synced_at = ?, mirror_expires_at = lease_expires_at WHERE id = 1",
      [cursor, time]
    )
  end

  defp readable?(state), do: state["can_pull"] == 1 and is_integer(state["mirror_expires_at"])

  defp record!(conn, state, raw, opts) do
    event = normalize_event!(conn, raw, state["host_id"])
    existing = event_row(conn, event["host_id"], event["event_id"])

    existing =
      if existing && Keyword.get(opts, :sync, false) != true do
        execute!(
          conn,
          "UPDATE shell_history_events SET sync_enabled = 0 WHERE host_id = ? AND event_id = ?",
          [event["host_id"], event["event_id"]]
        )

        execute!(conn, "DELETE FROM shell_history_outbox WHERE event_id = ?", [event["event_id"]])
        Map.put(existing, "sync_enabled", 0)
      else
        existing
      end

    cond do
      existing && existing["deleted"] == 1 && event["deleted"] != true ->
        Store.rollback(conn, :deleted)

      existing && event["deleted"] != true && event["revision"] < existing["revision"] ->
        {stored_event(existing), false}

      existing && event["deleted"] != true && event["revision"] == existing["revision"] ->
        if fingerprint(event) != existing["fingerprint"],
          do: Store.rollback(conn, :revision_conflict)

        {stored_event(existing), false}

      true ->
        event = dominant_tombstone(event, existing)
        {share, generation} = sharing(state, existing, Keyword.get(opts, :sync, false), now(opts))
        ensure_room!(conn, state, existing)
        put!(conn, event, existing, 1, share, generation, now(opts))
        queue!(conn, event, share, generation, now(opts))
        {event, true}
    end
  end

  defp apply_remote!(conn, state, raw, opts) do
    event = normalize_event!(conn, raw, nil)
    existing = event_row(conn, event["host_id"], event["event_id"])

    cond do
      existing && existing["deleted"] == 1 && event["deleted"] != true ->
        :ok

      existing && event["deleted"] != true && event["revision"] < existing["revision"] ->
        :ok

      existing && event["deleted"] != true && event["revision"] == existing["revision"] ->
        if fingerprint(event) != existing["fingerprint"],
          do: Store.rollback(conn, :revision_conflict)

      true ->
        ensure_room!(conn, state, existing)
        event = dominant_tombstone(event, existing)
        local = if existing, do: existing["local"], else: 0
        share = if existing, do: existing["sync_enabled"], else: 0
        put!(conn, event, existing, local, share, state["generation"], now(opts))

        if event["host_id"] == state["host_id"] do
          sql =
            if event["deleted"] == true,
              do: "DELETE FROM shell_history_outbox WHERE event_id = ?",
              else: "DELETE FROM shell_history_outbox WHERE event_id = ? AND revision <= ?"

          params =
            if event["deleted"] == true,
              do: [event["event_id"]],
              else: [event["event_id"], event["revision"]]

          execute!(conn, sql, params)
        end
    end
  end

  defp put!(conn, event, existing, local, share, generation, recorded_at) do
    execute!(
      conn,
      """
      INSERT INTO shell_history_events(host_id, event_id, revision, deleted, local, sync_enabled, generation,
        payload, fingerprint, command, cwd, repo, shell, occurred_at, exit_code, recorded_at)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(host_id, event_id) DO UPDATE SET
        revision = excluded.revision, deleted = excluded.deleted, local = excluded.local,
        sync_enabled = excluded.sync_enabled, generation = excluded.generation, payload = excluded.payload,
        fingerprint = excluded.fingerprint, command = excluded.command, cwd = excluded.cwd,
        repo = excluded.repo, shell = excluded.shell, occurred_at = excluded.occurred_at,
        exit_code = excluded.exit_code
      """,
      [
        event["host_id"],
        event["event_id"],
        event["revision"],
        bool(event["deleted"] == true),
        local,
        share,
        generation,
        encode(event),
        fingerprint(event),
        event["command"],
        event["cwd"],
        event["repo"],
        event["shell"],
        event["occurred_at"],
        event["exit_code"],
        if(existing, do: existing["recorded_at"], else: recorded_at)
      ]
    )
  end

  defp queue!(conn, event, 1, generation, time) do
    execute!(
      conn,
      "INSERT INTO shell_history_outbox(event_id, revision, generation, added_at) VALUES (?, ?, ?, ?) ON CONFLICT(event_id) DO UPDATE SET revision = excluded.revision, generation = excluded.generation",
      [event["event_id"], event["revision"], generation, time]
    )
  end

  defp queue!(conn, event, _, _, _),
    do: execute!(conn, "DELETE FROM shell_history_outbox WHERE event_id = ?", [event["event_id"]])

  defp sharing(state, existing, enabled, _time) do
    cond do
      enabled != true or (existing && existing["sync_enabled"] == 0) -> {0, 0}
      state["write_allowed"] != 1 -> {0, 0}
      true -> {1, state["generation"]}
    end
  end

  defp current!(conn, opts) do
    state = state!(conn)

    time = now(opts)

    cond do
      state["lease_expires_at"] && not valid_lease?(state, time) ->
        clear_mirror!(conn)

        execute!(
          conn,
          "UPDATE shell_history_state SET can_push = 0, can_pull = 0, lease_issued_at = NULL, lease_expires_at = NULL WHERE id = 1"
        )

        state!(conn)

      readable?(state) and state["mirror_expires_at"] <= time ->
        # The transport remains valid. Retain the committed cursor for retry.
        execute!(conn, "UPDATE shell_history_state SET mirror_expires_at = NULL WHERE id = 1")
        Map.put(state, "mirror_expires_at", nil)

      true ->
        state
    end
  end

  defp retire!(conn) do
    clear_mirror!(conn)
    retire_queue!(conn)
  end

  defp revoke!(conn) do
    retire!(conn)

    execute!(
      conn,
      "UPDATE shell_history_state SET can_push = 0, can_pull = 0, write_allowed = 0, lease_issued_at = NULL, lease_expires_at = NULL WHERE id = 1"
    )
  end

  defp clear_mirror!(conn) do
    execute!(conn, "DELETE FROM shell_history_events WHERE local = 0")

    execute!(
      conn,
      "UPDATE shell_history_state SET cursor = 0, last_synced_at = NULL, mirror_expires_at = NULL WHERE id = 1"
    )
  end

  defp retire_queue!(conn) do
    execute!(conn, "DELETE FROM shell_history_outbox")
    execute!(conn, "UPDATE shell_history_events SET sync_enabled = 0 WHERE local = 1")
  end

  defp valid_lease?(state, time),
    do:
      is_integer(state["lease_issued_at"]) and is_integer(state["lease_expires_at"]) and
        time >= state["lease_issued_at"] and time < state["lease_expires_at"]

  defp authorize_context!(conn, state, expected, permission) do
    unless is_map(expected) and state["generation"] > 0 and state[permission] == 1 and
             Enum.all?(~w(account generation group_id), &(expected[&1] == state[&1])),
           do: Store.rollback(conn, :stale_authorization)
  end

  defp context(state) do
    Map.take(state, ~w(account generation group_id cursor))
    |> Map.merge(%{
      "push" => state["can_push"] == 1,
      "pull" => state["can_pull"] == 1,
      "mirror_ready" => readable?(state)
    })
  end

  defp prune!(conn, state, time) do
    execute!(
      conn,
      """
      UPDATE shell_history_events SET payload = NULL, command = NULL, cwd = NULL, repo = NULL,
        shell = NULL, exit_code = NULL
      WHERE deleted = 0 AND payload IS NOT NULL AND COALESCE(occurred_at, recorded_at) < ?
        AND NOT EXISTS (SELECT 1 FROM shell_history_outbox o
          WHERE shell_history_events.host_id = ? AND o.event_id = shell_history_events.event_id)
      """,
      [time - state["retention_days"] * 86_400, state["host_id"]]
    )
  end

  defp ensure_room!(conn, state, nil) do
    if count(conn, "shell_history_events") >= state["max_entries"],
      do: Store.rollback(conn, :capacity)
  end

  defp ensure_room!(_conn, _state, _existing), do: :ok

  defp capacity!(conn, state) do
    row =
      one(
        conn,
        "SELECT COALESCE(SUM(length(CAST(payload AS BLOB)) + COALESCE(length(CAST(command AS BLOB)), 0) + COALESCE(length(CAST(cwd AS BLOB)), 0) + COALESCE(length(CAST(repo AS BLOB)), 0)), 0) AS bytes FROM shell_history_events"
      )

    if count(conn, "shell_history_events") > state["max_entries"] or
         row["bytes"] > state["max_bytes"],
       do: Store.rollback(conn, :capacity)
  end

  defp normalize_event!(conn, raw, origin) do
    unless is_map(raw), do: Store.rollback(conn, :invalid_event)
    event_id = event_id!(conn, raw["event_id"])
    host_id = raw["host_id"] || origin

    unless text?(host_id, 256) and (is_nil(origin) or origin == host_id) and
             positive?(raw["revision"]),
           do: Store.rollback(conn, :invalid_event)

    if raw["deleted"] == true do
      tombstone(host_id, event_id, raw["revision"])
    else
      event =
        Map.take(raw, @event_keys) |> Map.put("event_id", event_id) |> Map.put("host_id", host_id)

      event = Enum.reduce(@event_keys, event, &Map.put_new(&2, &1, nil))

      unless event["shell"] in ~w(bash zsh fish) and event["source"] in ~w(live import) and
               text?(event["command"], 16_384) and optional_text?(event["session_id"], 256) and
               optional_integer?(event["seq"]) and optional_text?(event["cwd"], 4_096) and
               optional_text?(event["repo"], 1_024) and optional_integer?(event["occurred_at"]) and
               optional_integer?(event["duration_ms"]) and optional_integer?(event["exit_code"]),
             do: Store.rollback(conn, :invalid_event)

      event
    end
  end

  defp dominant_tombstone(%{"deleted" => true} = event, existing) when is_map(existing),
    do: Map.put(event, "revision", max(event["revision"], existing["revision"]))

  defp dominant_tombstone(event, _), do: event

  defp tombstone(host_id, event_id, revision),
    do: %{"host_id" => host_id, "event_id" => event_id, "revision" => revision, "deleted" => true}

  defp stored_event(%{"payload" => nil} = row),
    do: %{
      "host_id" => row["host_id"],
      "event_id" => row["event_id"],
      "revision" => row["revision"],
      "pruned" => true
    }

  defp stored_event(row), do: decode(row["payload"])

  defp event_id!(conn, value) do
    if is_binary(value) and Regex.match?(@uuid, value),
      do: String.downcase(value),
      else: Store.rollback(conn, :invalid_event_id)
  end

  defp search_filters(query, filters) when is_binary(query) and is_map(filters) do
    with true <- String.valid?(query) and byte_size(query) <= 4_096,
         true <- valid_search_filters?(filters),
         {:ok, cursor_sql, cursor_params} <- cursor_filter(filters["cursor"]) do
      limit = clamp(filters["limit"], 20)
      filters = Map.take(filters, ~w(host_id shell exit_code cwd repo since until))

      {clauses, params} =
        Enum.reduce(filters, {["instr(command, ?) > 0"], [query]}, fn
          {"since", value}, {sql, params} -> {sql ++ ["occurred_at >= ?"], params ++ [value]}
          {"until", value}, {sql, params} -> {sql ++ ["occurred_at <= ?"], params ++ [value]}
          {key, value}, {sql, params} -> {sql ++ [key <> " = ?"], params ++ [value]}
        end)

      {:ok, clauses ++ cursor_sql, params ++ cursor_params, limit}
    else
      _ -> {:error, :invalid_search}
    end
  end

  defp search_filters(_, _), do: {:error, :invalid_search}

  defp valid_search_filters?(filters) do
    Enum.all?(filters, fn
      {key, value} when key in ~w(host_id cwd repo) ->
        text?(value, 4_096)

      {"shell", value} ->
        value in ~w(bash zsh fish)

      {key, value} when key in ~w(exit_code since until) ->
        is_integer(value) and value >= 0 and value <= @max_integer

      {"limit", value} ->
        is_integer(value) and value > 0

      {"cursor", _value} ->
        true

      _ ->
        false
    end)
  end

  defp cursor_filter(nil), do: {:ok, [], []}

  defp cursor_filter(%{"occurred_at" => time, "host_id" => host, "event_id" => id} = cursor)
       when map_size(cursor) == 3 do
    if optional_integer?(time) and text?(host, 256) and is_binary(id) and Regex.match?(@uuid, id) do
      tie = "(host_id > ? OR (host_id = ? AND event_id > ?))"

      if is_nil(time),
        do: {:ok, ["(occurred_at IS NULL AND #{tie})"], [host, host, String.downcase(id)]},
        else:
          {:ok, ["(occurred_at < ? OR occurred_at IS NULL OR (occurred_at = ? AND #{tie}))"],
           [time, time, host, host, String.downcase(id)]}
    else
      {:error, :invalid_cursor}
    end
  end

  defp cursor_filter(_), do: {:error, :invalid_cursor}
  defp cursor(row), do: Map.take(row, ~w(occurred_at host_id event_id))

  defp normalize_manifest(manifest) when is_map(manifest) do
    valid =
      Enum.all?(Map.keys(manifest), &(&1 in @manifest_keys)) and
        manifest["version"] == 1 and
        text?(manifest["source_id"], 256) and text?(manifest["generation"], 256) and
        manifest["shell"] in ~w(bash zsh fish) and optional_integer?(manifest["position"]) and
        is_integer(manifest["position"]) and optional_integer?(manifest["record_count"]) and
        is_integer(manifest["record_count"]) and manifest["position"] <= manifest["record_count"] and
        is_integer(manifest["boundary_bytes"]) and manifest["boundary_bytes"] >= 0 and
        is_binary(manifest["boundary_sha256"]) and
        Regex.match?(~r/\A[0-9a-f]{64}\z/, manifest["boundary_sha256"])

    if valid, do: {:ok, manifest}, else: {:error, :invalid_manifest}
  end

  defp normalize_manifest(_), do: {:error, :invalid_manifest}

  defp validate_import!(_conn, nil, _manifest, _hash), do: :ok

  defp validate_import!(conn, row, manifest, hash) do
    previous = decode(row["manifest"])

    unless Map.delete(previous, "position") == Map.delete(manifest, "position"),
      do: Store.rollback(conn, :import_boundary_changed)

    if row["position"] == manifest["position"] and row["page_hash"] != hash,
      do: Store.rollback(conn, :import_conflict)
  end

  defp valid_grant(grant) when is_map(grant) do
    if positive?(grant["generation"]) and text?(grant["group_id"], 256) and
         is_integer(grant["lease_seconds"]) and grant["lease_seconds"] in 1..900 and
         is_boolean(grant["push"]) and is_boolean(grant["pull"]),
       do: :ok,
       else: {:error, :invalid_grant}
  end

  defp valid_grant(_), do: {:error, :invalid_grant}

  defp valid_results(results, sent) when is_list(results) and is_list(sent) do
    sent_keys = MapSet.new(sent, &{&1["event_id"], &1["revision"]})

    valid =
      length(results) <= length(sent) and
        Enum.all?(results, fn result ->
          is_map(result) and result["status"] in @statuses and
            MapSet.member?(sent_keys, {result["event_id"], result["revision"]})
        end)

    keys = if valid, do: Enum.map(results, &{&1["event_id"], &1["revision"]}), else: []
    if valid and length(Enum.uniq(keys)) == length(keys), do: :ok, else: {:error, :invalid_ack}
  end

  defp valid_results(_, _), do: {:error, :invalid_ack}

  defp valid_page(page) when is_map(page) do
    if is_list(page["events"]) and length(page["events"]) <= 50 and
         is_integer(page["cursor"]) and page["cursor"] >= 0 and page["cursor"] <= @max_integer and
         is_boolean(page["more"]),
       do: :ok,
       else: {:error, :invalid_page}
  end

  defp valid_page(_), do: {:error, :invalid_page}

  defp config(opts) do
    host_id = Keyword.get(opts, :host_id)
    account = Keyword.get(opts, :account)
    entries = Keyword.get(opts, :max_entries, 100_000)
    bytes = Keyword.get(opts, :max_bytes, 67_108_864)
    retention = Keyword.get(opts, :retention_days, 90)

    if text?(host_id, 256) and text?(account, 256) and positive?(entries) and positive?(bytes) and
         is_integer(retention) and retention in 1..36_500,
       do: {:ok, [host_id, account, entries, bytes, retention]},
       else: {:error, :invalid_config}
  end

  defp history_table?(name),
    do:
      name in @tables or String.starts_with?(name, "sqlite_") or
        String.starts_with?(name, "__turso_internal")

  defp text?(value, max),
    do: is_binary(value) and byte_size(value) in 1..max and String.valid?(value)

  defp optional_text?(nil, _max), do: true
  defp optional_text?(value, max), do: text?(value, max)
  defp optional_integer?(nil), do: true
  defp optional_integer?(value), do: is_integer(value) and value >= 0 and value <= @max_integer
  defp positive?(value), do: is_integer(value) and value > 0 and value <= @max_integer
  defp clamp(value, _default) when is_integer(value) and value > 0, do: min(value, 50)
  defp clamp(_, default), do: default
  defp bool(true), do: 1
  defp bool(_), do: 0

  defp now(opts) do
    case Keyword.get(opts, :now) do
      nil -> System.system_time(:second)
      fun when is_function(fun, 0) -> fun.()
      value when is_integer(value) -> value
    end
  end

  defp state!(conn),
    do:
      one(conn, "SELECT * FROM shell_history_state WHERE id = 1") ||
        Store.rollback(conn, :not_initialized)

  defp event_row(conn, host, id),
    do:
      one(conn, "SELECT * FROM shell_history_events WHERE host_id = ? AND event_id = ?", [
        host,
        id
      ])

  defp import_row(conn, source, generation),
    do:
      one(conn, "SELECT * FROM shell_history_imports WHERE source_id = ? AND generation = ?", [
        source,
        generation
      ])

  defp count(conn, table), do: one(conn, "SELECT COUNT(*) AS n FROM #{table}")["n"]
  defp one(conn, sql, params \\ []), do: query!(conn, sql, params) |> List.first()

  defp query!(conn, sql, params \\ []) do
    case Store.query(conn, sql, params) do
      {:ok, %Result{rows: rows}} -> rows
      {:error, _} -> Store.rollback(conn, :storage_error)
    end
  end

  defp execute!(conn, sql, params \\ []) do
    case Store.execute(conn, sql, params) do
      {:ok, _} -> :ok
      {:error, _} -> Store.rollback(conn, :storage_error)
    end
  end

  defp encode(value), do: Formata.JSON.encode!(value)
  defp decode(value), do: Formata.JSON.decode!(value)

  defp fingerprint(value),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(value, [:deterministic]))
      |> Base.encode16(case: :lower)

  defp unwrap_ok({:ok, :ok}), do: :ok
  defp unwrap_ok(other), do: other

  defp transaction(store, opts, fun) do
    case Store.transaction(store, fun) do
      {:error, _} = error ->
        expire(store, opts)
        error

      result ->
        result
    end
  end
end
