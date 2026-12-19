defmodule Backplane.Plugins.Sync.Run do
  @moduledoc """
  Database-fenced sync ownership. The source row serializes claims, configuration
  changes and final publication. No lock or connection spans network work.
  """
  use Ecto.Schema
  import Ecto.Query
  alias Backplane.Plugins.Source
  alias Backplane.Repo

  @primary_key {:id, Ecto.UUID, autogenerate: true}
  @lease_ms 90_000

  schema "plugin_sync_runs" do
    field :source_id, Ecto.UUID
    field :config_version, :integer
    field :owner, :string
    field :trigger, :string
    field :status, :string
    field :started_at, :utc_datetime_usec
    field :lease_until, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    field :reason, :string
  end

  def history(source_id, limit \\ 10) do
    Repo.all(
      from(r in __MODULE__,
        where: r.source_id == ^source_id,
        order_by: [desc: r.started_at],
        limit: ^limit
      )
    )
  end

  def due_ids(limit) do
    now = db_now()
    running = from(r in active(now), select: r.source_id)

    Repo.all(
      from(s in Source,
        where: s.enabled and not s.sync_paused and s.id not in subquery(running),
        where:
          is_nil(s.last_attempt_at) or
            fragment(
              "greatest(? + (? * interval '1 second'), ?) <= ?",
              s.last_attempt_at,
              s.interval_seconds,
              s.next_retry_at,
              type(^now, :utc_datetime_usec)
            ),
        order_by: [asc_nulls_first: s.last_attempt_at, asc: s.id],
        limit: ^limit,
        select: s.id
      )
    )
  end

  def claim(id, trigger) do
    Repo.transact(fn ->
      with {:ok, source} <- lock_source(id),
           now = db_now(),
           :ok <- check_due(source, trigger, now),
           :ok <- reserve_slot(id, now) do
        run =
          Repo.insert!(%__MODULE__{
            source_id: source.id,
            config_version: source.config_version,
            owner: Atom.to_string(node()),
            trigger: Atom.to_string(trigger),
            status: "running",
            started_at: now,
            lease_until: DateTime.add(now, @lease_ms, :millisecond)
          })

        prune_history(id)
        {:ok, {run, source}}
      end
    end)
  end

  defp reserve_slot(id, now) do
    # The global check and insert share this short transaction. Heartbeats only
    # renew unexpired rows, so they cannot increase the number of active runs.
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended('plugin-sync-capacity', 0))")
    limit = Application.get_env(:backplane_plugins, :sync_concurrency, 8)

    if Repo.exists?(where(active(now), [r], r.source_id == ^id)) or
         Repo.aggregate(active(now), :count) >= limit do
      {:error, :sync_busy}
    else
      Repo.update_all(
        from(r in __MODULE__, where: r.source_id == ^id and r.status == "running"),
        set: [status: "superseded", reason: "lease_expired", finished_at: now]
      )

      :ok
    end
  end

  defp active(now),
    do: from(r in __MODULE__, where: r.status == "running" and r.lease_until > ^now)

  defp prune_history(id) do
    old =
      from(r in __MODULE__,
        where: r.source_id == ^id and r.status != "running",
        order_by: [desc: r.started_at],
        offset: 49,
        select: r.id
      )

    Repo.delete_all(from(r in __MODULE__, where: r.id in subquery(old)))
  end

  defp check_due(%{last_attempt_at: nil}, _, _), do: :ok
  defp check_due(_, :manual, _), do: :ok

  defp check_due(source, :scheduled, now) do
    retry_at = source.next_retry_at

    if DateTime.diff(now, source.last_attempt_at) >= source.interval_seconds and
         (is_nil(retry_at) or DateTime.compare(now, retry_at) != :lt),
       do: :ok,
       else: {:error, :not_due}
  end

  def heartbeat_interval, do: div(@lease_ms, 3)

  def renew(run) do
    Repo.transact(fn ->
      with {:ok, _source} <- current(run) do
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended('plugin-sync-capacity', 0))")
        update_owned(run, lease_until: DateTime.add(db_now(), @lease_ms, :millisecond))
      end
    end)
  end

  def finish(run, callback) do
    Repo.transact(fn ->
      with {:ok, source} <- current(run) do
        result = callback.(source, db_now())
        {status, reason} = outcome(result)

        with {:ok, _} <- update_owned(run, status: status, reason: reason, finished_at: db_now()) do
          # Commit the failure diagnostic while returning its error to the caller.
          {:ok, result}
        end
      end
    end)
    |> case do
      {:ok, result} -> result
      error -> error
    end
  end

  defp outcome({:ok, %{source: source}}), do: {source.status, nil}
  defp outcome({:error, reason}) when is_atom(reason), do: {"failed", Atom.to_string(reason)}
  defp outcome({:error, _}), do: {"failed", "sync_failed"}

  defp current(run) do
    with {:ok, source} <- lock_source(run.source_id) do
      cond do
        source.config_version != run.config_version -> {:error, :source_changed}
        not Repo.exists?(owned(run)) -> {:error, :sync_superseded}
        true -> {:ok, source}
      end
    end
  end

  defp lock_source(id) do
    case Repo.one(from(s in Source, where: s.id == ^id, lock: "FOR UPDATE")) do
      nil -> {:error, :not_found}
      %Source{enabled: false} -> {:error, :source_disabled}
      %Source{sync_paused: true} -> {:error, :source_paused}
      source -> {:ok, source}
    end
  end

  defp update_owned(run, attrs) do
    case Repo.update_all(owned(run), set: attrs) do
      {1, _} -> {:ok, :updated}
      _ -> {:error, :sync_superseded}
    end
  end

  defp owned(run) do
    from(r in __MODULE__,
      where:
        r.id == ^run.id and r.source_id == ^run.source_id and r.owner == ^run.owner and
          r.config_version == ^run.config_version and r.status == "running" and
          r.lease_until > fragment("clock_timestamp() AT TIME ZONE 'UTC'")
    )
  end

  defp db_now do
    %{rows: [[now]]} = Repo.query!("SELECT clock_timestamp() AT TIME ZONE 'UTC'")
    DateTime.from_naive!(now, "Etc/UTC")
  end
end
