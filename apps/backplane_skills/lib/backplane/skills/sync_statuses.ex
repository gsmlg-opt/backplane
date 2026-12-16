defmodule Backplane.Skills.SyncStatuses do
  @moduledoc """
  Persistence for host-reported skill sync results.
  """

  import Ecto.Query

  alias Backplane.Repo
  alias Backplane.Skills.{Host, HostStatus, Skill}

  @status_fields ~w(skill_id skill_slug skill_name desired_version installed_version desired_checksum installed_checksum targets status error metadata)a
  @row_fields [:host_id, :skill_key | @status_fields]

  @doc "Records host-reported skill sync results."
  @spec record_sync_result(Host.t(), map()) :: {:ok, [HostStatus.t()]} | {:error, term()}
  def record_sync_result(%Host{} = host, %{"results" => results}) when is_list(results) do
    if Enum.all?(results, &is_map/1) do
      upsert_results(host, results)
    else
      {:error, :invalid_payload}
    end
  end

  def record_sync_result(%Host{}, _payload) do
    {:error, :invalid_payload}
  end

  defp upsert_results(_host, []), do: {:ok, []}

  defp upsert_results(host, results) do
    changesets = Enum.map(results, &HostStatus.changeset(%HostStatus{}, status_attrs(host, &1)))

    case Enum.find(changesets, &(not &1.valid?)) do
      nil -> Repo.transaction(fn -> upsert_validated(host, changesets) end)
      invalid -> {:error, %{invalid | action: :insert}}
    end
  end

  defp upsert_validated(host, changesets) do
    validate_references(host, changesets)

    rows =
      Enum.map(changesets, fn changeset ->
        changeset
        |> Ecto.Changeset.apply_changes()
        |> Map.take(@row_fields)
      end)

    {rows, existing} = match_previous(host.id, rows)

    # PostgreSQL cannot update the same target twice. Keep the last report per key.
    # AgentManage records the last sync time even when no skill has changed.
    # Avoid rewriting every row and its indexes on each scheduled heartbeat.
    now = DateTime.utc_now()

    saved =
      rows
      |> Map.new(&{&1.skill_key, &1})
      |> Map.values()
      |> Enum.reject(&unchanged?(&1, existing))
      |> Enum.sort_by(& &1.skill_key)
      |> Enum.map(&Map.merge(&1, %{id: Ecto.UUID.generate(), inserted_at: now, updated_at: now}))
      |> Enum.chunk_every(1000)
      |> Enum.reduce(existing, fn batch, acc ->
        {_count, saved} =
          Repo.insert_all(HostStatus, batch,
            conflict_target: [:host_id, :skill_key],
            on_conflict: {:replace, [:updated_at | @status_fields]},
            returning: true
          )

        Map.merge(acc, Map.new(saved, &{&1.skill_key, &1}))
      end)

    Enum.map(rows, fn row ->
      struct(Map.fetch!(saved, row.skill_key), row)
    end)
  end

  defp match_previous(host_id, rows) do
    keys = Enum.map(rows, & &1.skill_key)

    removed =
      for %{skill_id: nil, status: "removed", skill_slug: slug} <- rows, is_binary(slug), do: slug

    previous =
      Repo.all(
        from s in HostStatus,
          where: s.host_id == ^host_id,
          where:
            s.skill_key in ^keys or
              (s.skill_slug in ^removed and not like(s.skill_key, "historical:%"))
      )

    # The local manifest retains the slug but may not have a catalog ID.
    # Reuse a single unambiguous identity on removal, even after FK nilification.
    by_slug = Enum.group_by(previous, & &1.skill_slug)

    matched =
      Enum.map(rows, fn
        %{skill_id: nil, status: "removed", skill_slug: slug} = row when is_binary(slug) ->
          case by_slug[slug] do
            [%{skill_key: "id:" <> _ = key}] -> %{row | skill_key: key}
            _ -> row
          end

        row ->
          row
      end)

    {matched, Map.new(previous, &{&1.skill_key, &1})}
  end

  defp unchanged?(row, existing) do
    case Map.fetch(existing, row.skill_key) do
      {:ok, stored} -> Map.take(stored, @row_fields) == row
      :error -> false
    end
  end

  defp validate_references(host, changesets) do
    # Serialize comparison and writes for the same host. Lock the referenced
    # skills against deletion until the validated batch has been committed.
    unless Repo.one(
             from h in Host, where: h.id == ^host.id, select: h.id, lock: "FOR NO KEY UPDATE"
           ) do
      missing_reference(hd(changesets), :host_id)
    end

    ids =
      changesets
      |> Enum.map(&Ecto.Changeset.get_field(&1, :skill_id))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    existing =
      Repo.all(
        from s in Skill, where: s.id in ^ids, order_by: s.id, select: s.id, lock: "FOR KEY SHARE"
      )
      |> MapSet.new()

    case Enum.find(changesets, fn changeset ->
           id = Ecto.Changeset.get_field(changeset, :skill_id)
           not is_nil(id) and not MapSet.member?(existing, id)
         end) do
      nil -> :ok
      changeset -> missing_reference(changeset, :skill_id)
    end
  end

  defp missing_reference(changeset, field) do
    changeset
    |> Ecto.Changeset.add_error(field, "does not exist",
      constraint: :foreign,
      constraint_name: "skill_host_statuses_#{field}_fkey"
    )
    |> Map.put(:action, :insert)
    |> Repo.rollback()
  end

  defp status_attrs(host, result) do
    %{
      host_id: host.id,
      skill_id: result["skill_id"],
      skill_slug: result["skill_slug"],
      skill_name: result["skill_name"],
      desired_version: result["desired_version"],
      installed_version: result["installed_version"],
      desired_checksum: value_or_checksum(result, "desired_checksum"),
      installed_checksum: value_or_checksum(result, "installed_checksum"),
      targets: Map.get(result, "targets") || [],
      status: result["status"],
      error: result["error"],
      metadata: Map.get(result, "metadata") || %{}
    }
  end

  defp value_or_checksum(result, key) do
    if Map.has_key?(result, key) do
      result[key]
    else
      result["checksum"]
    end
  end
end
