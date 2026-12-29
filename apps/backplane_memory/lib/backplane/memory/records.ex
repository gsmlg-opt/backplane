defmodule Backplane.Memory.Records do
  @moduledoc """
  Global memory store: remember, forget, inspect, search and list recent records.

  Provenance fields are descriptive only and never used to authorize access.
  """

  import Ecto.Query

  alias Backplane.Memory.{HostSnapshots, Record}
  alias Backplane.Memory.Records.Search

  @default_recent_limit 20
  @max_recent_limit 100
  @max_changed_limit 500
  @future_tolerance_seconds 300

  @spec remember(map()) :: {:ok, Record.t()} | {:error, Ecto.Changeset.t()}
  # Check provenance before idempotency lookup, including replace/2 replays.
  def remember(%{"writer" => "host_collector"} = attrs) do
    {:error, Record.changeset(%Record{}, prepare(attrs))}
  end

  def remember(attrs) when is_map(attrs) do
    attrs = prepare(attrs)

    with key when is_binary(key) <- attrs["request_key"],
         %Record{} = existing <- repo().get_by(Record, request_key: key) do
      {:ok, existing}
    else
      _ -> insert(attrs)
    end
  end

  @doc """
  Inserts `attrs` (same path as `remember/1`) and marks the active record `old_id`
  superseded by it, in one transaction.

  When `attrs["request_key"]` hits a different record that is no longer active,
  nothing changes and `{:error, :replacement_not_active}` is returned, so an
  active record is never superseded by an inactive one.
  """
  @spec replace(Ecto.UUID.t(), map()) ::
          {:ok, Record.t()}
          | {:error, :not_found | :not_active | :replacement_not_active | Ecto.Changeset.t()}
  def replace(old_id, attrs) when is_map(attrs) do
    with {:ok, uuid} <- Ecto.UUID.cast(old_id),
         %Record{} = existing <- repo().get(Record, uuid) do
      repo().transaction(fn ->
        lock_fact_slots([existing, prepare(attrs)])
        old = Record |> where([r], r.id == ^uuid) |> lock("FOR UPDATE") |> repo().one!()

        with {:active, true} <- {:active, old.status == "active"},
             {:ok, new} <- remember(attrs),
             {:ok, _} <- supersede_old(old, new) do
          new
        else
          {:active, false} -> repo().rollback(:not_active)
          {:error, reason} -> repo().rollback(reason)
        end
      end)
      |> tap(fn
        {:ok, _} -> enqueue_embedding()
        _ -> :ok
      end)
    else
      _ -> {:error, :not_found}
    end
  end

  # A request_key hit returns the old row itself; it must stay active.
  defp supersede_old(%Record{id: id} = old, %Record{id: id}), do: {:ok, old}

  defp supersede_old(_old, %Record{writer: "host_collector"}),
    do: {:error, :replacement_not_active}

  defp supersede_old(_old, %Record{status: status}) when status != "active",
    do: {:error, :replacement_not_active}

  defp supersede_old(old, new) do
    old
    |> Ecto.Changeset.change(%{
      status: "superseded",
      superseded_by: new.id,
      updated_at: DateTime.utc_now()
    })
    |> repo().update()
  end

  @doc "Active agent-written records of a session, optionally restricted to `host_id`."
  @spec agent_written_for_session(String.t() | nil, String.t()) :: [Record.t()]
  def agent_written_for_session(host_id, session_id) do
    Record
    |> where([r], r.writer == "agent" and r.status == "active" and r.session_id == ^session_id)
    |> then(fn q -> if host_id, do: where(q, [r], r.host_id == ^host_id), else: q end)
    |> order_by([r], asc: r.inserted_at, asc: r.id)
    |> repo().all()
  end

  @spec forget(Ecto.UUID.t(), String.t()) :: {:ok, Record.t()} | {:error, :not_found}
  def forget(id, reason) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Record{} = record <- repo().get(Record, uuid) do
      # A later explicit forget invalidates a maintenance receipt, even if
      # retirement has already taken the record out of active recall.
      if record.status != "active" and not HostSnapshots.retired?(record) do
        {:ok, record}
      else
        record
        |> Ecto.Changeset.change(%{
          forgotten_reason: reason,
          forgotten_at: DateTime.utc_now()
        })
        # Also persist this intent if a concurrent restore has just committed.
        |> Ecto.Changeset.force_change(:status, "forgotten")
        |> repo().update()
      end
    else
      _ -> {:error, :not_found}
    end
  end

  @spec get(Ecto.UUID.t()) ::
          {:ok, %{record: Record.t(), history: [Record.t()]}} | {:error, :not_found}
  def get(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Record{} = record <- repo().get(Record, uuid) do
      {:ok, %{record: record, history: history([record.id], [])}}
    else
      _ -> {:error, :not_found}
    end
  end

  @spec search(String.t(), map()) :: [Record.t()]
  defdelegate search(query, filters \\ %{}), to: Search

  defdelegate page(query, filters, page, size, sorting), to: Search

  @spec recent(map()) :: [Record.t()]
  def recent(filters \\ %{}) do
    limit = Search.clamp(filters["limit"], @default_recent_limit, @max_recent_limit)

    Record
    |> where([r], r.kind == "worklog" and r.status == "active")
    |> Search.filter_equal(:host_id, filters["host_id"])
    |> Search.filter_equal(:agent_id, filters["agent_id"])
    |> Search.filter_time(:since, filters["since"])
    |> order_by([r], desc: r.observed_at, desc: r.inserted_at)
    |> limit(^limit)
    |> repo().all()
  end

  @doc """
  Lists records newest-first without a text query. Accepts the same string-key
  filters as `search/2` (`host_id`, `agent_id`, `kind`, `writer`, `status`,
  `include_inactive`, `since`, `until`, `limit`).
  """
  @spec list(map()) :: [Record.t()]
  def list(filters \\ %{}) do
    limit = Search.clamp(filters["limit"], @default_recent_limit, @max_recent_limit)

    Record
    |> Search.filter_host_collectors(filters)
    |> then(fn q ->
      if filters["include_inactive"] == true, do: q, else: where(q, [r], r.status == "active")
    end)
    |> Search.filter_equal(:host_id, filters["host_id"])
    |> Search.filter_equal(:agent_id, filters["agent_id"])
    |> Search.filter_equal(:kind, filters["kind"])
    |> Search.filter_equal(:writer, filters["writer"])
    |> Search.filter_equal(:status, filters["status"])
    |> Search.filter_time(:since, filters["since"])
    |> Search.filter_time(:until, filters["until"])
    |> order_by([r], desc: r.observed_at, desc: r.inserted_at)
    |> limit(^limit)
    |> repo().all()
  end

  @doc """
  Records written by `host_id` (all statuses), ordered `updated_at, id` ascending and
  strictly after the optional `(updated_at, id)` cursor. `limit` is clamped to 1..500.
  """
  @spec changed_since(String.t(), nil | %{updated_at: DateTime.t(), id: Ecto.UUID.t()}, integer()) ::
          [Record.t()]
  def changed_since(host_id, cursor, limit) do
    limit = limit |> max(1) |> min(@max_changed_limit)

    Record
    |> where([r], r.host_id == ^host_id)
    |> after_cursor(cursor)
    |> order_by([r], asc: r.updated_at, asc: r.id)
    |> limit(^limit)
    |> repo().all()
  end

  defp after_cursor(query, nil), do: query

  defp after_cursor(query, %{updated_at: at, id: id}) do
    where(query, [r], r.updated_at > ^at or (r.updated_at == ^at and r.id > ^id))
  end

  @doc """
  Pulls committed changes below PostgreSQL's oldest active transaction. The
  exclusive horizon keeps a delayed commit from landing behind an issued cursor.
  A cursor starting at zero also replays legacy rows once for existing mirrors.
  """
  @spec sync_page(String.t(), %{xid: non_neg_integer(), id: Ecto.UUID.t()}, integer()) ::
          [Record.t()] | {:error, :sync_history_requires_rebase | :invalid_sync_cursor}
  def sync_page(host_id, %{xid: xid, id: id}, limit) do
    limit = limit |> max(1) |> min(@max_changed_limit)

    with :ok <- sync_history_valid?(host_id, xid) do
      Record
      |> where([r], r.host_id == ^host_id)
      |> where([r], r.sync_xid > ^xid or (r.sync_xid == ^xid and r.id > ^id))
      |> where(
        [r],
        fragment("? < pg_snapshot_xmin(pg_current_snapshot())::text::bigint", r.sync_xid)
      )
      |> order_by([r], asc: r.sync_xid, asc: r.id)
      |> limit(^limit)
      |> repo().all()
    end
  end

  # A visible XID from beyond this snapshot's upper bound can only be imported
  # history or invalid metadata. An ordinary in-flight row is invisible here.
  # The host/XID index keeps this diagnostic bounded without privileged queries.
  defp sync_history_valid?(host_id, cursor_xid) do
    {latest, upper} =
      Record
      |> where([r], r.host_id == ^host_id)
      |> select([r], {
        max(r.sync_xid),
        fragment("pg_snapshot_xmax(pg_current_snapshot())::text::bigint")
      })
      |> repo().one()

    cond do
      is_integer(latest) and latest >= upper -> {:error, :sync_history_requires_rebase}
      cursor_xid >= upper -> {:error, :invalid_sync_cursor}
      true -> :ok
    end
  end

  @doc "Serializes a record to the string-keyed map returned by the memory tools and host pull."
  @spec to_map(Record.t()) :: map()
  def to_map(%Record{} = r) do
    %{
      "id" => r.id,
      "kind" => r.kind,
      "title" => r.title,
      "content" => r.content,
      "subjects" => r.subjects,
      "property" => r.property,
      "tags" => r.tags,
      "status" => r.status,
      "superseded_by" => r.superseded_by,
      "forgotten_reason" => r.forgotten_reason,
      "observed_at" => r.observed_at,
      "updated_at" => DateTime.to_iso8601(r.updated_at),
      "provenance" => %{
        "writer" => r.writer,
        "host" => r.host_id,
        "agent" => r.agent_id,
        "integration" => r.integration,
        "session" => r.session_id,
        "client" => r.client_id,
        "source_event_ids" => r.source_event_ids
      }
    }
  end

  @doc """
  Normalizes subjects to lowercase `type`/`key` maps and returns them with
  sorted, deduplicated `"type:key"` strings.
  """
  @spec normalize_subjects(list()) :: {[map()], [String.t()]}
  def normalize_subjects(subjects) when is_list(subjects) do
    normalized =
      subjects
      |> Enum.map(fn s -> {norm(s["type"] || s[:type]), norm(s["key"] || s[:key])} end)
      |> Enum.reject(fn {t, k} -> t == "" or k == "" end)
      |> Enum.uniq()
      |> Enum.sort()

    {Enum.map(normalized, fn {t, k} -> %{"type" => t, "key" => k} end),
     Enum.map(normalized, fn {t, k} -> "#{t}:#{k}" end)}
  end

  def normalize_subjects(_), do: {[], []}

  defp norm(nil), do: ""
  defp norm(v), do: v |> to_string() |> String.trim() |> String.downcase()

  defp prepare(attrs) do
    {subjects, keys} = normalize_subjects(attrs["subjects"] || [])

    attrs
    |> Map.put_new("kind", "note")
    |> Map.put_new_lazy("observed_at", &DateTime.utc_now/0)
    |> Map.update!("observed_at", &clamp_future/1)
    |> Map.put("subjects", subjects)
    |> Map.put("subject_keys", keys)
  end

  defp clamp_future(observed_at) do
    now = DateTime.utc_now()

    with {:ok, at} <- to_datetime(observed_at),
         :gt <- DateTime.compare(at, DateTime.add(now, @future_tolerance_seconds, :second)) do
      now
    else
      _ -> observed_at
    end
  end

  defp to_datetime(%DateTime{} = dt), do: {:ok, dt}

  defp to_datetime(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _offset} -> {:ok, dt}
      error -> error
    end
  end

  defp to_datetime(_), do: :error

  defp insert(attrs) do
    result =
      repo().transaction(fn ->
        lock_fact_slots([attrs])

        case %Record{} |> Record.changeset(attrs) |> repo().insert() do
          {:ok, record} ->
            supersede(record)

          {:error, changeset} ->
            repo().rollback(changeset)
        end
      end)

    case result do
      {:ok, record} ->
        enqueue_embedding()
        {:ok, record}

      {:error, %Ecto.Changeset{} = changeset} ->
        # Lost a request_key race: return the winner instead of failing.
        case attrs["request_key"] && repo().get_by(Record, request_key: attrs["request_key"]) do
          %Record{} = existing -> {:ok, existing}
          _ -> {:error, changeset}
        end
    end
  end

  # Lock before inserting, including the empty slot. Row locks alone cannot
  # serialize two writers when no active fact exists yet. Replacements acquire
  # every involved slot in stable order before locking the replaced record.
  defp lock_fact_slots(records) do
    records
    |> Enum.map(&fact_slot/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.each(fn slot ->
      repo().query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [slot])
    end)
  end

  defp fact_slot(%Record{kind: kind, property: property, subject_keys: keys}),
    do: fact_slot(%{"kind" => kind, "property" => property, "subject_keys" => keys})

  defp fact_slot(%{"kind" => "fact", "property" => property, "subject_keys" => [_ | _] = keys})
       when is_binary(property) do
    digest = :crypto.hash(:sha256, Formata.JSON.encode!([keys, property]))
    "memory:fact:" <> Base.encode16(digest, case: :lower)
  end

  defp fact_slot(_), do: nil

  @doc """
  Enqueue backfill after the outermost write commits. A replacement or a
  guarded agent tool may wrap remember/1 in another transaction. The caller
  that owns that transaction enqueues after success, and cron covers a missed enqueue.
  """
  def enqueue_embedding do
    if not repo().in_transaction?() and Backplane.Memory.Embedding.Client.configured?() do
      %{}
      |> Backplane.Memory.Workers.EmbedRecordsWorker.new()
      |> Styx.insert()
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # Supersession follows observation time, not arrival order: a fact observed
  # earlier than an active same-slot fact (e.g. an offline write uploaded late)
  # is stored already superseded by the newer one. Every status change bumps
  # `updated_at` so host pulls (`changed_since/3`) re-send the old row.
  defp supersede(%Record{kind: "fact", property: property, subject_keys: [_ | _]} = record)
       when is_binary(property) do
    same_slot =
      where(
        Record,
        [r],
        r.kind == "fact" and r.status == "active" and r.writer != "host_collector" and
          r.property == ^property and r.subject_keys == ^record.subject_keys and
          r.id != ^record.id
      )

    newer =
      same_slot
      |> where([r], r.observed_at > ^record.observed_at)
      |> order_by([r], desc: r.observed_at, desc: r.inserted_at)
      |> limit(1)
      |> repo().one()

    case newer do
      nil ->
        same_slot
        |> where([r], r.observed_at <= ^record.observed_at)
        |> repo().update_all(
          set: [status: "superseded", superseded_by: record.id, updated_at: DateTime.utc_now()]
        )

        record

      %Record{id: newer_id} ->
        record
        |> Ecto.Changeset.change(%{status: "superseded", superseded_by: newer_id})
        |> repo().update!()
    end
  end

  defp supersede(record), do: record

  defp history([], acc), do: acc |> Enum.sort_by(&{&1.observed_at, &1.inserted_at}, :desc)

  defp history(ids, acc) do
    older = Record |> where([r], r.superseded_by in ^ids) |> repo().all()
    history(Enum.map(older, & &1.id), acc ++ older)
  end

  defp repo, do: Application.fetch_env!(:backplane_memory, :repo)
end
