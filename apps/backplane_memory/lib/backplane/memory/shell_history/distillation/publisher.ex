defmodule Backplane.Memory.ShellHistory.Distillation.Publisher do
  @moduledoc false

  import Ecto.Query

  alias Backplane.Memory.{Record, Records}
  alias Backplane.Memory.ShellHistory.Distillation.{Candidate, Evidence, Policy}

  @integration "shell_history_distillation"

  # Other Memory writers do not take a slot advisory lock. This short NOWAIT lock
  # serializes publication with them without changing their API or superseding them.
  def lock do
    case repo().query("LOCK TABLE memory_records IN SHARE ROW EXCLUSIVE MODE NOWAIT", [],
           log: false
         ) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :busy}
    end
  end

  def publish(candidate, task, withdraw) do
    with :ok <- lock() do
      rows =
        Record
        |> where([r], r.subject_keys == ^task.subject_keys and r.property == ^task.property)
        |> limit(101)
        |> repo().all(log: false)

      active = Enum.filter(rows, &(&1.status == "active"))

      cond do
        length(rows) > 100 ->
          conflict(candidate, "ambiguous_slot")

        Enum.any?(
          rows,
          &(&1.status != "active" and Policy.record_fingerprint(&1) == candidate.fingerprint)
        ) ->
          conflict(candidate, "previously_withdrawn")

        length(active) == 1 and Policy.record_fingerprint(hd(active)) == candidate.fingerprint and
            hd(active).writer in ["user", "agent", "memory_agent"] ->
          associate(candidate, hd(active), "duplicate", false, withdraw)

        active != [] ->
          conflict(candidate, "existing_memory")

        true ->
          insert(candidate, withdraw)
      end
    end
  end

  # Never use remember/1 here: its fact supersession is intentionally broader
  # than this human-confirmed, insert-or-conflict publication contract.
  defp insert(candidate, withdraw) do
    attrs =
      candidate.payload
      |> Map.merge(%{
        "writer" => "memory_agent",
        "integration" => @integration,
        "source_event_ids" => [],
        "observed_at" => DateTime.utc_now(),
        "request_key" => "shell-history-distillation:" <> candidate.fingerprint
      })
      |> Map.put(
        "subject_keys",
        elem(Records.normalize_subjects(candidate.payload["subjects"]), 1)
      )

    case repo().insert(Record.changeset(%Record{}, attrs), log: false) do
      {:ok, record} -> associate(candidate, record, "published", true, withdraw)
      {:error, _} -> {:error, :publication_conflict}
    end
  end

  defp associate(candidate, record, status, owns, withdraw) do
    changes = %{
      status: status,
      memory_record_id: record.id,
      owns_record: owns,
      record_guard: if(owns, do: guard(record)),
      withdraw_if_unsupported: withdraw,
      confirmed_at: DateTime.utc_now(),
      withdrawal_status: "supported",
      reason: nil
    }

    case repo().update(Ecto.Changeset.change(candidate, changes), log: false) do
      {:ok, row} -> {:ok, row}
      {:error, _} -> {:error, :publication_conflict}
    end
  end

  defp conflict(candidate, reason) do
    case repo().update(Ecto.Changeset.change(candidate, status: "conflict", reason: reason),
           log: false
         ) do
      {:ok, row} -> {:ok, row}
      {:error, _} -> {:error, :publication_conflict}
    end
  end

  # The caller already invalidated affected support. Do not lock or mutate
  # another group's candidates while holding the Memory table lock.
  def withdraw_unsupported(record_ids) do
    case Enum.reject(Enum.uniq(record_ids), &is_nil/1) do
      [] ->
        {:ok, %{}}

      ids ->
        with :ok <- lock() do
          {:ok, Map.new(ids, &{&1, withdraw_one(&1)})}
        end
    end
  end

  defp withdraw_one(id) do
    if supported?(id) do
      "supported"
    else
      owner =
        Candidate
        |> where([c], c.memory_record_id == ^id and c.owns_record)
        |> repo().one(log: false)

      record = repo().get(Record, id, log: false)

      cond do
        is_nil(record) or record.status != "active" ->
          "already_inactive"

        owner && owner.withdraw_if_unsupported && record.writer == "memory_agent" &&
          record.integration == @integration && owner.record_guard == guard(record) &&
            not review_required?(id) ->
          changes = %{
            status: "forgotten",
            forgotten_at: DateTime.utc_now(),
            forgotten_reason: "shell_history_distillation:source_revoked"
          }

          case repo().update(Ecto.Changeset.change(record, changes), log: false) do
            {:ok, _} -> "forgotten"
            {:error, _} -> repo().rollback(:withdrawal_failed)
          end

        true ->
          "review_required"
      end
    end
  end

  # A confirmed decision to require review survives loss of the underlying
  # evidence, irrespective of the order in which the supports are withdrawn.
  defp review_required?(id) do
    repo().exists?(
      from(c in Candidate,
        where:
          c.memory_record_id == ^id and not is_nil(c.confirmed_at) and
            not c.withdraw_if_unsupported
      ),
      log: false
    )
  end

  defp supported?(id) do
    Candidate
    |> where([c], c.memory_record_id == ^id and c.status in ["published", "duplicate"])
    |> repo().all(log: false)
    |> Enum.any?(fn candidate ->
      count =
        Evidence
        |> where([e], e.id in ^candidate.evidence_ids and is_nil(e.revoked_at))
        |> repo().aggregate(:count, :id, log: false)

      count == length(candidate.evidence_ids) and count > 0
    end)
  end

  defp guard(record) do
    record
    |> Map.from_struct()
    |> Map.drop([:__meta__, :embedding, :embedding_key])
    |> Policy.digest()
  end

  defp repo, do: Application.fetch_env!(:backplane_memory, :repo)
end
