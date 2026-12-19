defmodule Backplane.Skills.WriteLock do
  @moduledoc """
  Transaction lock order for all skill writers: source row, sorted identities
  and slugs, skill row, then blob. Locks survive nested calls up to the outer
  transaction's commit or rollback, including an interrupted publication.
  """

  import Ecto.Query
  alias Backplane.Repo
  alias Backplane.Skills.{Skill, SkillSource}

  def skills(records) do
    keys =
      records
      |> Enum.flat_map(fn %{id: id, slug: slug} -> ["skills/id/#{id}", "skills/slug/#{slug}"] end)
      |> Enum.uniq()
      |> Enum.sort()

    lock(keys)
  end

  # DB references do not encode a store. Serialize aliases of the same store
  # (and conservatively, separate stores using the same DB) by digest.
  def blob(ref), do: lock(["skills/blob/" <> ref])

  def try_blob(ref) do
    true = Repo.in_transaction?()

    %{rows: [[locked]]} =
      Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 0))", [
        "skills/blob/" <> ref
      ])

    locked
  end

  defp lock(keys) do
    true = Repo.in_transaction?()

    Repo.query!(
      """
      SELECT pg_advisory_xact_lock(hashtextextended(key, 0))
      FROM unnest($1::text[]) AS keys(key) ORDER BY key COLLATE "C"
      """,
      [keys]
    )

    :ok
  end

  @doc "Lock a previously observed row and reject stale ownership or publication data."
  def current(%Skill{} = expected) do
    with :ok <- lock_source(expected),
         :ok <- skills([expected]),
         %Skill{} = current <-
           Repo.one(from s in Skill, where: s.id == ^expected.id, lock: "FOR UPDATE") do
      fields =
        ~w(slug source_kind source_uri source_rev meta content_hash archive_ref current_revision updated_at)a

      if Map.take(expected, fields) == Map.take(current, fields),
        do: {:ok, current},
        else: {:error, Ecto.Changeset.add_error(Ecto.Changeset.change(expected), :id, "is stale")}
    else
      nil -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp lock_source(%Skill{source_kind: "github", meta: %{"github_source_id" => id}}),
    do: source(id)

  defp lock_source(_), do: :ok

  def source(id) do
    if Repo.one(from s in SkillSource, where: s.id == ^id, lock: "FOR SHARE"),
      do: :ok,
      else: {:error, :source_not_found}
  end
end
