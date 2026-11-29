defmodule Backplane.Plugins.Marketplaces do
  @moduledoc "Operator-curated marketplaces that publish selected local releases independently of channels."
  import Ecto.Query
  alias Backplane.{Plugins, Repo}
  alias Backplane.Plugins.{Marketplace, Plugin, Release}
  alias Backplane.Plugins.Marketplace.Entry

  def list do
    Marketplace
    |> order_by(:slug)
    |> Repo.all()
    |> Repo.preload(:entries)
    |> Enum.map(&with_release_ids/1)
  end

  def create(attrs), do: save(%Marketplace{}, attrs)

  def backplane!, do: get_by_slug!("backplane")

  def get_by_slug!(slug) do
    Marketplace
    |> Repo.get_by!(slug: slug)
    |> Repo.preload(:entries)
    |> with_release_ids()
  end

  def update(%Marketplace{} = market, attrs), do: save(market, attrs)
  def delete(%Marketplace{slug: "backplane"}), do: {:error, :built_in}
  def delete(%Marketplace{} = market), do: Repo.delete(market, allow_stale: true)

  defp save(market, attrs) do
    Repo.transact(fn ->
      with {:ok, current} <- lock_current(market),
           changeset = Marketplace.changeset(current, attrs),
           {:ok, selected} <- Ecto.Changeset.apply_action(changeset, :validate),
           :ok <- validate_releases(selected.release_ids, changeset),
           {:ok, saved} <- Repo.insert_or_update(changeset) do
        Repo.delete_all(from e in Entry, where: e.marketplace_id == ^saved.id)
        entries = Enum.map(selected.release_ids, &%{marketplace_id: saved.id, release_id: &1})
        Repo.insert_all(Entry, entries)
        {:ok, %{saved | release_ids: selected.release_ids}}
      end
    end)
  end

  defp lock_current(%Marketplace{id: nil} = market), do: {:ok, market}

  defp lock_current(market) do
    case Repo.one(from m in Marketplace, where: m.id == ^market.id, lock: "FOR UPDATE") do
      nil -> {:error, :not_found}
      current -> {:ok, current |> Repo.preload(:entries) |> with_release_ids()}
    end
  end

  defp with_release_ids(market),
    do: %{market | release_ids: Enum.map(market.entries, & &1.release_id)}

  defp validate_releases(ids, changeset) when is_list(ids) do
    plugins =
      Repo.all(
        from r in Release,
          where: r.id in ^ids,
          select: {r.plugin_id, r.manifest["name"]}
      )

    duplicate_names =
      for {name, count} <- Enum.frequencies_by(plugins, &elem(&1, 1)), count > 1, do: name

    cond do
      length(plugins) != length(ids) ->
        invalid(changeset, "select distinct local releases")

      length(Enum.uniq_by(plugins, &elem(&1, 0))) != length(ids) ->
        invalid(changeset, "select one release per plugin")

      duplicate_names != [] ->
        invalid(changeset, "select one plugin for each duplicate name: %{names}",
          names: duplicate_names |> Enum.sort() |> Enum.join(", ")
        )

      true ->
        :ok
    end
  end

  defp validate_releases(_, changeset), do: invalid(changeset, "expected a list of releases")

  defp invalid(changeset, message, options \\ []),
    do: {:error, Ecto.Changeset.add_error(changeset, :release_ids, message, options)}

  def catalog(slug) do
    case Repo.get_by(Marketplace, slug: slug) do
      nil ->
        {:error, :not_found}

      market ->
        rows =
          Repo.all(
            from e in Entry,
              join: r in Release,
              on: r.id == e.release_id,
              join: p in Plugin,
              on: p.id == r.plugin_id,
              where: e.marketplace_id == ^market.id and p.enabled,
              order_by: p.identity,
              select:
                {p,
                 struct(r, [
                   :id,
                   :manifest,
                   :upstream_version,
                   :artifact_digest,
                   :source_commit,
                   :source_path,
                   :diagnostics,
                   :published_at
                 ])}
          )

        {:ok, Enum.map(rows, fn {p, r} -> Plugins.descriptor(p, r) end)}
    end
  end

  @doc "Read a digest currently published by this marketplace, optionally requiring its exact pin."
  def artifact_by_digest(slug, digest, release_id \\ nil) do
    query =
      from r in Release,
        join: p in Plugin,
        on: p.id == r.plugin_id,
        join: e in Entry,
        on: e.release_id == r.id,
        join: m in Marketplace,
        on: m.id == e.marketplace_id,
        where: m.slug == ^slug and r.artifact_digest == ^digest and p.enabled,
        select: r.artifact,
        limit: 1

    query = if release_id, do: where(query, [r], r.id == ^release_id), else: query
    Plugins.verify_artifact(Repo.one(query), digest)
  end
end
