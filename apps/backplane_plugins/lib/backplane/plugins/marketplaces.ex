defmodule Backplane.Plugins.Marketplaces do
  @moduledoc "Operator-curated marketplaces that publish selected local releases independently of channels."
  import Ecto.Query
  alias Backplane.{Plugins, Repo}
  alias Backplane.Plugins.{Channel, Marketplace, Plugin, Release, Source}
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

  @doc "Replace the choices offered by an editor while preserving pins it could not display."
  def update_selection(%Marketplace{} = market, release_ids, editable_plugin_ids),
    do: save(market, %{release_ids: release_ids}, editable_plugin_ids)

  def delete(%Marketplace{slug: "backplane"}), do: {:error, :built_in}
  def delete(%Marketplace{} = market), do: Repo.delete(market, allow_stale: true)

  defp save(market, attrs, editable_plugin_ids \\ nil) do
    Repo.transact(fn ->
      with {:ok, current} <- lock_current(market),
           changeset = Marketplace.changeset(current, attrs),
           {:ok, selected} <- Ecto.Changeset.apply_action(changeset, :validate),
           :ok <- validate_releases(selected.release_ids, changeset, editable_plugin_ids),
           {:ok, saved} <- Repo.insert_or_update(changeset) do
        existing = from e in Entry, where: e.marketplace_id == ^saved.id

        editable =
          if editable_plugin_ids do
            releases = from r in Release, where: r.plugin_id in ^editable_plugin_ids, select: r.id
            where(existing, [e], e.release_id in subquery(releases))
          else
            existing
          end

        Repo.delete_all(editable)
        entries = Enum.map(selected.release_ids, &%{marketplace_id: saved.id, release_id: &1})
        Repo.insert_all(Entry, entries)
        {:ok, saved |> Repo.preload(:entries, force: true) |> with_release_ids()}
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

  # Both administration and distribution use the same availability boundary.
  defp available_plugins do
    from p in Plugin,
      as: :plugin,
      left_join: s in Source,
      as: :source,
      on: s.id == p.source_id,
      where: p.enabled and (is_nil(p.source_id) or s.enabled)
  end

  def choices do
    rows =
      Repo.all(
        from [plugin: p] in available_plugins(),
          left_join: r in Release,
          on: r.plugin_id == p.id,
          order_by: [p.identity, desc: r.inserted_at, asc: r.id],
          select: {p, struct(r, [:id, :upstream_version, :artifact_digest, :published_at])}
      )

    rows
    |> Enum.chunk_by(fn {p, _} -> p.id end)
    |> Enum.map(fn [{plugin, _} | _] = group ->
      {plugin, for({_, %Release{} = release} <- group, do: release)}
    end)
  end

  defp available_releases do
    from [plugin: p] in available_plugins(),
      join: r in Release,
      as: :release,
      on: r.plugin_id == p.id
  end

  defp validate_releases(ids, changeset, editable_plugin_ids) when is_list(ids) do
    releases = available_releases()

    releases =
      if editable_plugin_ids,
        do: where(releases, [plugin: p], p.id in ^editable_plugin_ids),
        else: releases

    plugins =
      Repo.all(
        from [plugin: p, release: r] in releases,
          where: r.id in ^ids,
          order_by: p.id,
          lock: fragment("FOR SHARE OF ?, ?", p, r),
          select: r.plugin_id
      )

    cond do
      length(plugins) != length(ids) ->
        invalid(changeset, "select distinct available releases")

      length(Enum.uniq(plugins)) != length(ids) ->
        invalid(changeset, "select one release per plugin")

      true ->
        :ok
    end
  end

  defp validate_releases(_, changeset, _), do: invalid(changeset, "expected a list of releases")

  defp invalid(changeset, message),
    do: {:error, Ecto.Changeset.add_error(changeset, :release_ids, message)}

  # Rank the whole selection before applying an artifact digest or exact-release filter.
  defp preferred_release_ids(query) do
    from [plugin: p, source: s, release: r] in query,
      distinct: r.manifest["name"],
      order_by: [asc: coalesce(s.priority, 100), desc: is_nil(p.source_id), asc: p.identity],
      select: r.id
  end

  defp pinned_releases(slug) do
    from [release: r] in available_releases(),
      join: e in Entry,
      on: e.release_id == r.id,
      join: m in Marketplace,
      on: m.id == e.marketplace_id,
      where: m.slug == ^slug
  end

  defp descriptors(query) do
    winners = preferred_release_ids(query)
    fields = Release.__schema__(:fields) -- [:artifact, :raw_manifest]

    Repo.all(
      from r in Release,
        join: p in Plugin,
        on: p.id == r.plugin_id,
        where: r.id in subquery(winners),
        order_by: p.identity,
        select: {p, struct(r, ^fields)}
    )
    |> Enum.map(fn {p, r} -> Plugins.descriptor(p, r) end)
  end

  def catalog(slug) do
    case Repo.get_by(Marketplace, slug: slug) do
      nil -> {:error, :not_found}
      _market -> {:ok, slug |> pinned_releases() |> descriptors()}
    end
  end

  @doc "Select the preferred channel releases within an optional plugin scope for native export."
  def channel_releases(channel, plugin_ids) do
    query =
      from [release: r] in available_releases(),
        join: c in Channel,
        on: c.release_id == r.id,
        where: c.name == ^channel

    query = if plugin_ids, do: where(query, [plugin: p], p.id in ^plugin_ids), else: query
    descriptors(query)
  end

  @doc "Read a digest currently published by this marketplace, optionally requiring its exact pin."
  def artifact_by_digest(slug, digest, release_id \\ nil) do
    winners = slug |> pinned_releases() |> preferred_release_ids()

    query =
      from r in Release,
        where: r.id in subquery(winners) and r.artifact_digest == ^digest,
        select: r.artifact,
        limit: 1

    query = if release_id, do: where(query, [r], r.id == ^release_id), else: query
    Plugins.verify_artifact(Repo.one(query), digest)
  end
end
