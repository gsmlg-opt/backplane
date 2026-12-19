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
      join: e in Entry,
      on: e.release_id == r.id,
      join: m in Marketplace,
      as: :market,
      on: m.id == e.marketplace_id,
      select_merge: %{market_id: m.id, slug: m.slug}
  end

  def pins_for(market_ids) do
    Repo.all(from [market: m] in pinned(), where: m.id in ^market_ids)
  end

  def release_states([]), do: []

  def release_states(ids) do
    markets = from e in Entry, where: e.release_id in ^ids, select: e.marketplace_id
    wanted = MapSet.new(ids)

    from([market: m] in pinned(), where: m.id in subquery(markets))
    |> Repo.all()
    |> resolve()
    |> Enum.filter(&MapSet.member?(wanted, &1.release_id))
    |> Enum.map(&Map.take(&1, [:release_id, :slug, :state]))
  end

  def options do
    Repo.all(
      from [plugin: p, release: r] in available(candidates()),
        order_by: [p.identity, desc: r.inserted_at, asc: r.id]
    )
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
