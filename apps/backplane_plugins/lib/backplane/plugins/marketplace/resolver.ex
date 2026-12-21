defmodule Backplane.Plugins.Marketplace.Resolver do
  @moduledoc false
  import Ecto.Query

  alias Backplane.Plugins.{Marketplace, Plugin, Release, Source}
  alias Backplane.Plugins.Marketplace.Entry
  alias Backplane.Repo

  # Used by PostgreSQL for distribution and by the editor for proposed changes.
  # The C collation gives identity the same byte ordering as Elixir strings.
  @order [:priority, :external, :identity]

  def candidates do
    from p in Plugin,
      as: :plugin,
      left_join: s in Source,
      as: :source,
      on: s.id == p.source_id,
      left_join: r in Release,
      as: :release,
      on: r.plugin_id == p.id,
      select: %{
        plugin_id: p.id,
        plugin_name: p.name,
        publisher: p.publisher,
        identity: fragment("? COLLATE \"C\"", p.identity),
        enabled: p.enabled,
        source_id: p.source_id,
        source: coalesce(s.name, p.publisher),
        source_enabled: is_nil(p.source_id) or s.enabled,
        external: not is_nil(p.source_id),
        priority: coalesce(s.priority, 100),
        release_id: r.id,
        name: fragment("? ->> 'name'", r.manifest),
        version: r.upstream_version,
        digest: r.artifact_digest,
        published_at: r.published_at
      }
  end

  def available(query) do
    from [plugin: p, source: s] in query,
      where: p.enabled and (is_nil(p.source_id) or s.enabled)
  end

  def preferred_ids(query) do
    from row in subquery(available(query)),
      distinct: row.name,
      order_by: ^@order,
      select: row.release_id
  end

  def pinned do
    from [release: r] in candidates(),
      join: e in subquery(effective_entries()),
      on: e.release_id == r.id,
      join: m in Marketplace,
      as: :market,
      on: m.id == e.marketplace_id,
      select_merge: %{market_id: m.id, slug: m.slug, follow_latest: e.follow_latest}
  end

  defp effective_entries do
    latest =
      from release in Release,
        as: :release,
        where:
          parent_as(:entry).follow_latest and release.plugin_id == parent_as(:anchor).plugin_id,
        limit: 1,
        select: %{id: release.id}

    from entry in Entry,
      as: :entry,
      join: anchor in Release,
      as: :anchor,
      on: anchor.id == entry.release_id,
      left_lateral_join: newest in subquery(latest_first(latest)),
      on: true,
      select: %{
        marketplace_id: entry.marketplace_id,
        release_id: type(coalesce(newest.id, entry.release_id), Ecto.UUID),
        follow_latest: entry.follow_latest
      }
  end

  def pins_for(market_ids) do
    Repo.all(from [market: m] in pinned(), where: m.id in ^market_ids)
  end

  def release_states([]), do: []

  def release_states(ids) do
    markets =
      from entry in subquery(effective_entries()),
        where: entry.release_id in ^ids,
        select: entry.marketplace_id

    wanted = MapSet.new(ids)

    from([market: m] in pinned(), where: m.id in subquery(markets))
    |> Repo.all()
    |> resolve()
    |> Enum.filter(&MapSet.member?(wanted, &1.release_id))
    |> Enum.map(&Map.take(&1, [:release_id, :slug, :state]))
  end

  def options do
    from([plugin: plugin] in available(candidates()), order_by: plugin.identity)
    |> latest_first()
    |> Repo.all()
  end

  def selection_options(delta) do
    latest = for item <- delta, item.follow_latest, do: item.plugin_id
    exact = for item <- delta, item.to, not item.follow_latest, do: item.to

    from([release: release] in available(candidates()),
      where: release.plugin_id in ^latest or release.id in ^exact,
      distinct: release.plugin_id
    )
    |> latest_first()
    |> Repo.all()
  end

  defp latest_first(query) do
    from [release: release] in query, order_by: [desc: release.inserted_at, asc: release.id]
  end

  def choices(rows) do
    rows
    |> Enum.chunk_by(& &1.plugin_id)
    |> Enum.map(fn [row | _] = group ->
      plugin = %Plugin{
        id: row.plugin_id,
        name: row.plugin_name,
        identity: row.identity,
        publisher: row.publisher,
        source_id: row.source_id
      }

      versions =
        for item <- group, item.release_id do
          %Release{
            id: item.release_id,
            plugin_id: item.plugin_id,
            upstream_version: item.version,
            artifact_digest: item.digest,
            published_at: item.published_at
          }
        end

      {plugin, versions}
    end)
  end

  def available?(pin), do: pin.enabled and pin.source_enabled

  def resolve(rows) do
    rows
    |> Enum.group_by(&{&1.slug, &1.name})
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {_, pins} ->
      pins
      |> Enum.sort_by(fn pin ->
        [not available?(pin) | Enum.map(@order, &Map.fetch!(pin, &1))]
      end)
      |> Enum.with_index(fn pin, position -> Map.put(pin, :state, state(pin, position)) end)
    end)
  end

  defp state(pin, position) do
    cond do
      not available?(pin) -> :disabled
      position == 0 -> :active
      true -> :standby
    end
  end
end
