defmodule Backplane.Memory.ShellHistory.Distillation.Lifecycle do
  @moduledoc false

  import Ecto.Query

  alias Backplane.Memory.ShellHistory.Distillation.{Candidate, Evidence, Publisher, Source}
  alias Backplane.Memory.ShellHistory.Distillation.Task, as: DistillationTask

  # Called by History inside its group-locked transaction. It must participate in
  # that transaction so deletion/revocation and support withdrawal commit together.
  def invalidate(group_id, host_id, event_ids) when is_list(event_ids) or event_ids == :all do
    if repo().in_transaction?() do
      source_query =
        from(s in Source,
          join: t in DistillationTask,
          on: t.id == s.task_id,
          where: t.group_id == ^group_id and s.host_id == ^host_id,
          distinct: true,
          select: s.evidence_id
        )

      source_query =
        if event_ids == :all,
          do: source_query,
          else: where(source_query, [s], s.event_id in ^event_ids)

      source_ids = repo().all(source_query, log: false)

      origin_ids =
        if event_ids == :all do
          from(e in Evidence,
            join: t in DistillationTask,
            on: t.id == e.task_id,
            where: t.group_id == ^group_id and t.origin_host_id == ^host_id,
            select: e.id
          )
          |> repo().all(log: false)
        else
          []
        end

      invalidate_evidence(Enum.uniq(source_ids ++ origin_ids))
    else
      {:error, :transaction_required}
    end
  end

  def invalidate(_, _, _), do: {:error, :invalid_evidence}

  def revoke_task(task) do
    ids = repo().all(from(e in Evidence, where: e.task_id == ^task.id, select: e.id), log: false)
    invalidate_evidence(ids)
  end

  defp invalidate_evidence([]), do: :ok

  defp invalidate_evidence(ids) do
    now = DateTime.utc_now()
    task_ids = repo().all(from(e in Evidence, where: e.id in ^ids, select: e.task_id), log: false)

    affected =
      Candidate
      |> where([c], fragment("? && ?", c.evidence_ids, type(^ids, {:array, :binary_id})))
      |> repo().all(log: false)

    candidate_ids = Enum.map(affected, & &1.id)
    record_ids = Enum.map(affected, & &1.memory_record_id)

    repo().update_all(
      from(t in DistillationTask, where: t.id in ^task_ids),
      [
        set: [
          status: "invalidated",
          run_token: nil,
          lease_expires_at: nil,
          last_error: "source_unavailable",
          updated_at: now
        ]
      ],
      log: false
    )

    repo().update_all(
      from(e in Evidence, where: e.id in ^ids),
      [set: [summary: nil, validation: nil, revoked_at: now, updated_at: now]],
      log: false
    )

    repo().delete_all(from(s in Source, where: s.evidence_id in ^ids), log: false)

    repo().update_all(
      from(c in Candidate, where: c.id in ^candidate_ids),
      [set: [status: "invalidated", payload: %{}, reason: "source_unavailable", updated_at: now]],
      log: false
    )

    with {:ok, outcomes} <- Publisher.withdraw_unsupported(record_ids) do
      Enum.each(outcomes, fn {record_id, status} ->
        from(c in Candidate, where: c.id in ^candidate_ids and c.memory_record_id == ^record_id)
        |> repo().update_all([set: [withdrawal_status: status]], log: false)
      end)

      :ok
    end
  end

  defp repo, do: Application.fetch_env!(:backplane_memory, :repo)
end
