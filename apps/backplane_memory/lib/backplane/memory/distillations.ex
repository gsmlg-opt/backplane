defmodule Backplane.Memory.Distillations do
  @moduledoc "Lifecycle of per-session distillation runs (schedule, claim, complete, fail, block)."

  import Ecto.Query

  alias Backplane.Memory.{Config, Distillation, Records}
  alias Backplane.Memory.Distill.Receipt
  alias Backplane.Memory.Projections.ProjectedSession

  require Logger

  @type claim :: String.t() | %{subject_id: String.t(), attempts: non_neg_integer()}

  @spec schedule(map()) :: {:ok, Distillation.t()}
  def schedule(%{subject_id: subject_id} = session) do
    now = now()
    grace = if (session[:gap_count] || 0) > 0, do: Config.event_gap_grace_seconds(), else: 0
    due_at = DateTime.add(now, max(Config.distill_delay_seconds(), grace), :second)
    mode = mode_for(session)

    attrs = %{
      subject_id: subject_id,
      host_id: session[:host_id],
      session_id: session[:session_id],
      agent_id: session[:agent_id],
      integration: session[:integration],
      status: "pending",
      mode: mode,
      due_at: due_at,
      last_error: nil,
      inserted_at: now,
      updated_at: now
    }

    on_conflict =
      from(d in Distillation,
        update: [
          set: [
            host_id: ^attrs.host_id,
            session_id: ^attrs.session_id,
            agent_id: ^attrs.agent_id,
            integration: ^attrs.integration,
            status:
              fragment("CASE WHEN ? = 'running' THEN 'running' ELSE 'pending' END", d.status),
            mode: fragment("CASE WHEN ? = 'running' THEN ? ELSE ? END", d.status, d.mode, ^mode),
            rerun_requested: d.status == "running",
            due_at: ^due_at,
            last_error: nil,
            updated_at: ^now
          ]
        ]
      )

    repo().insert_all(Distillation, [attrs],
      on_conflict: on_conflict,
      conflict_target: :subject_id
    )

    {:ok, repo().get!(Distillation, subject_id)}
  end

  @spec claim_due(DateTime.t(), pos_integer()) :: [Distillation.t()]
  def claim_due(now, limit) do
    open_sessions =
      from(s in ProjectedSession,
        where: s.status in ["active", "stopped"],
        select: s.subject_id
      )

    ids =
      from(d in Distillation,
        where: d.status == "pending" and d.due_at <= ^now,
        where: d.subject_id not in subquery(open_sessions),
        order_by: [asc: d.due_at, asc: d.subject_id],
        limit: ^limit,
        lock: "FOR UPDATE SKIP LOCKED",
        select: d.subject_id
      )

    query =
      from(d in Distillation,
        join: s in subquery(ids),
        on: d.subject_id == s.subject_id,
        select: d,
        update: [
          set: [
            status: "running",
            started_at: ^now,
            heartbeat_at: ^now,
            updated_at: ^now,
            rerun_requested: false
          ],
          inc: [attempts: 1]
        ]
      )

    {_count, rows} = repo().update_all(query, [])

    Enum.map(rows, fn row ->
      case mode_for(row) do
        mode when mode == row.mode ->
          row

        mode ->
          repo().update_all(from(d in Distillation, where: d.subject_id == ^row.subject_id),
            set: [mode: mode]
          )

          %{row | mode: mode}
      end
    end)
  end

  @doc "Admits a worker's claimed attempt, or claims a direct pending run."
  def start_run(subject_id, attempt \\ nil) do
    {:ok, row} =
      repo().transaction(fn ->
        closed? = closed_session?(subject_id)

        case repo().one(
               from(d in Distillation, where: d.subject_id == ^subject_id, lock: "FOR UPDATE")
             ) do
          %Distillation{status: "running", attempts: current} = row
          when is_nil(attempt) or current == attempt ->
            if closed?, do: row, else: defer_claim(row)

          %Distillation{status: "pending"} = row when is_nil(attempt) and closed? ->
            row
            |> Ecto.Changeset.change(
              status: "running",
              attempts: row.attempts + 1,
              started_at: now(),
              heartbeat_at: now(),
              rerun_requested: false
            )
            |> repo().update!()

          _ ->
            nil
        end
      end)

    row
  end

  @doc "Commits observation receipts and progress under the current attempt's row lock."
  def record_chunk(claim, event_ids, through_sequence, records_written) do
    with_claim(claim, fn ->
      now = now()

      receipts =
        Enum.map(event_ids, &%{subject_id: claim.subject_id, event_id: &1, inserted_at: now})

      repo().insert_all(Receipt, receipts, on_conflict: :nothing)

      claim
      |> claim_query()
      |> update([d],
        set: [
          heartbeat_at: ^now,
          updated_at: ^now,
          distilled_through_sequence:
            fragment("GREATEST(?, ?)", d.distilled_through_sequence, ^through_sequence)
        ],
        inc: [records_written: ^records_written]
      )
      |> repo().update_all([])

      :ok
    end)
  end

  @doc "Fences a short Memory write against stale-running recovery."
  def with_claim(%{subject_id: subject_id, attempts: attempt}, fun) when is_function(fun, 0) do
    result =
      repo().transaction(fn ->
        closed? = closed_session?(subject_id)

        case repo().one(
               from(d in Distillation, where: d.subject_id == ^subject_id, lock: "FOR UPDATE")
             ) do
          %Distillation{status: "running", attempts: ^attempt} = row ->
            if closed? do
              fun.()
            else
              defer_claim(row)
              :claim_deferred
            end

          _ ->
            repo().rollback(:claim_lost)
        end
      end)

    case result do
      {:ok, :claim_deferred} -> {:error, :claim_lost}
      result -> result
    end
  end

  @doc """
  Records one completed chunk: advances the watermark to `through_sequence`,
  refreshes the heartbeat and adds `records_written` to the session total.
  """
  @spec record_progress(String.t(), integer(), non_neg_integer()) :: :ok
  def record_progress(subject_id, through_sequence, records_written) do
    now = now()

    from(d in Distillation, where: d.subject_id == ^subject_id)
    |> repo().update_all(
      set: [distilled_through_sequence: through_sequence, heartbeat_at: now, updated_at: now],
      inc: [records_written: records_written]
    )

    :ok
  end

  @spec complete(claim()) :: :ok
  def complete(%{} = claim), do: finish_claim(claim, fn -> complete_row(claim) end)
  def complete(subject_id) when is_binary(subject_id), do: complete_row(subject_id)

  defp complete_row(claim) do
    now = now()

    claim
    |> claim_query()
    |> update([d],
      set: [
        status: fragment("CASE WHEN ? THEN 'pending' ELSE 'completed' END", d.rerun_requested),
        rerun_requested: false,
        finished_at: ^now,
        last_error: nil,
        updated_at: ^now
      ]
    )
    |> repo().update_all([])

    :ok
  end

  @doc "Returns a run that stopped at the per-run chunk cap to `pending`, due now."
  @spec requeue(claim()) :: :ok
  def requeue(%{} = claim), do: finish_claim(claim, fn -> requeue_row(claim) end)
  def requeue(subject_id) when is_binary(subject_id), do: requeue_row(subject_id)

  defp requeue_row(claim) do
    now = now()

    claim
    |> claim_query()
    |> repo().update_all(
      set: [
        status: "pending",
        due_at: now,
        last_error: nil,
        rerun_requested: false,
        updated_at: now
      ]
    )

    :ok
  end

  @spec fail(claim(), String.t()) :: :ok
  def fail(%{} = claim, reason), do: finish_claim(claim, fn -> fail_row(claim, reason) end)
  def fail(subject_id, reason) when is_binary(subject_id), do: fail_row(subject_id, reason)

  defp fail_row(claim, reason) do
    subject_id = if is_binary(claim), do: claim, else: claim.subject_id
    Logger.warning("memory distillation failed subject=#{subject_id}: #{reason}")
    now = now()

    claim
    |> claim_query()
    |> update([d],
      set: [
        status: fragment("CASE WHEN ? THEN 'pending' ELSE 'failed' END", d.rerun_requested),
        rerun_requested: false,
        last_error: ^reason,
        finished_at: ^now,
        updated_at: ^now
      ]
    )
    |> repo().update_all([])

    :ok
  end

  @spec block_due(DateTime.t(), String.t()) :: non_neg_integer()
  def block_due(now, reason) do
    {count, _} =
      from(d in Distillation, where: d.status == "pending" and d.due_at <= ^now)
      |> repo().update_all(set: [status: "blocked", last_error: reason, updated_at: now])

    if count > 0,
      do: Logger.warning("memory distillation blocked #{count} due session(s): #{reason}")

    count
  end

  @spec unblock_all() :: non_neg_integer()
  def unblock_all do
    {count, _} =
      from(d in Distillation, where: d.status == "blocked")
      |> repo().update_all(set: [status: "pending", last_error: nil, updated_at: now()])

    count
  end

  @doc "Keep an active chunk claimed without advancing its progress."
  def heartbeat(%{} = claim) do
    case with_claim(claim, fn -> heartbeat_row(claim) end) do
      {:ok, result} -> result
      {:error, :claim_lost} -> {0, nil}
    end
  end

  def heartbeat(claim) do
    heartbeat_row(claim)
  end

  defp heartbeat_row(claim) do
    claim
    |> claim_query()
    |> where([d], d.status == "running")
    |> repo().update_all(set: [heartbeat_at: now()])
  end

  @doc "Resets running rows whose heartbeat is older than `older_than`."
  @spec reset_stale_running(DateTime.t()) :: non_neg_integer()
  def reset_stale_running(older_than) do
    {count, _} =
      from(d in Distillation,
        where:
          d.status == "running" and
            coalesce(d.heartbeat_at, d.started_at) < ^older_than
      )
      |> repo().update_all(set: [status: "pending", updated_at: now()])

    count
  end

  @spec retry(String.t()) :: {:ok, Distillation.t()} | {:error, :not_found}
  def retry(subject_id) do
    repo().transaction(fn ->
      if closed_session?(subject_id) do
        case retry_row(subject_id) do
          {:ok, row} -> row
          {:error, reason} -> repo().rollback(reason)
        end
      else
        repo().rollback(:not_found)
      end
    end)
  end

  defp retry_row(subject_id) do
    now = now()

    {count, _} =
      from(d in Distillation,
        where: d.subject_id == ^subject_id and d.status in ["failed", "blocked", "completed"]
      )
      |> repo().update_all(
        set: [status: "pending", due_at: now, last_error: nil, updated_at: now]
      )

    case {count, repo().get(Distillation, subject_id)} do
      {1, %Distillation{} = row} -> {:ok, row}
      _ -> {:error, :not_found}
    end
  end

  @doc "Explicitly schedules a closed projected session, including one predating distillation."
  def start_session(subject_id) do
    repo().transaction(fn ->
      query = from(s in ProjectedSession, where: s.subject_id == ^subject_id, lock: "FOR UPDATE")

      result =
        case repo().one(query) do
          %ProjectedSession{status: status} = session when status in ["completed", "abandoned"] ->
            if repo().get(Distillation, subject_id) do
              retry(subject_id)
            else
              with {:ok, _} <- schedule(Map.from_struct(session)), do: retry_now(subject_id)
            end

          _ ->
            {:error, :not_found}
        end

      case result do
        {:ok, row} -> row
        {:error, reason} -> repo().rollback(reason)
      end
    end)
  end

  defp retry_now(subject_id) do
    from(d in Distillation, where: d.subject_id == ^subject_id and d.status == "pending")
    |> repo().update_all(set: [due_at: now()])

    {:ok, repo().get!(Distillation, subject_id)}
  end

  defp closed_session?(subject_id) do
    case repo().one(
           from(s in ProjectedSession, where: s.subject_id == ^subject_id, lock: "FOR SHARE")
         ) do
      nil -> true
      %ProjectedSession{status: status} -> status in ["completed", "abandoned"]
    end
  end

  defp defer_claim(claim) do
    requeue_row(claim)
    nil
  end

  defp finish_claim(claim, fun) do
    with_claim(claim, fun)
    :ok
  end

  @spec running_count() :: non_neg_integer()
  def running_count do
    repo().aggregate(from(d in Distillation, where: d.status == "running"), :count)
  end

  @spec for_subjects([String.t()]) :: %{String.t() => Distillation.t()}
  def for_subjects(subject_ids) do
    from(d in Distillation, where: d.subject_id in ^subject_ids)
    |> repo().all()
    |> Map.new(&{&1.subject_id, &1})
  end

  @spec counts() :: %{String.t() => non_neg_integer()}
  def counts do
    from(d in Distillation, group_by: d.status, select: {d.status, count(d.subject_id)})
    |> repo().all()
    |> Map.new()
  end

  defp mode_for(%{session_id: session_id} = session) when is_binary(session_id) do
    case Records.agent_written_for_session(Map.get(session, :host_id), session_id) do
      [] -> "distill"
      _ -> "review"
    end
  end

  defp mode_for(_session), do: "distill"

  defp claim_query(%{subject_id: subject_id, attempts: attempt}),
    do:
      from(d in Distillation,
        where: d.subject_id == ^subject_id and d.status == "running" and d.attempts == ^attempt
      )

  defp claim_query(subject_id) when is_binary(subject_id),
    do: from(d in Distillation, where: d.subject_id == ^subject_id)

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)
  defp repo, do: Application.fetch_env!(:backplane_memory, :repo)
end
