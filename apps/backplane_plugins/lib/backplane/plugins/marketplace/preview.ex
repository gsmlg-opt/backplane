defmodule Backplane.Plugins.Marketplace.Preview do
  @moduledoc false

  import Ecto.Query
  alias Backplane.{Plugins, Repo}
  alias Backplane.Plugins.{Installation, Marketplace, Plugin, Release, Source}
  alias Backplane.Plugins.Marketplace.{Entry, Resolver}

  def editor(market) do
    editor = editor(market, Resolver.options())
    # A source could be disabled between loading the market and its options.
    # Never present an unavailable version as an editable selection.
    selected = Map.filter(editor.selected, fn {id, value} -> option(editor, id, value) != nil end)
    %{editor | selected: selected}
  end

  def editor(market, rows) do
    choices = Resolver.choices(rows)

    %{
      market: market,
      choices: choices,
      latest: for({plugin, [latest | _]} <- choices, into: %{}, do: {plugin.id, latest.id}),
      options: Map.new(for row <- rows, row.release_id, do: {row.release_id, row}),
      source_names: Map.new(rows, &{&1.source_id, &1.source}) |> Map.delete(nil),
      selected: market.pins |> Enum.filter(&Resolver.available?/1) |> selections()
    }
  end

  defp selections(pins) do
    Map.new(pins, &{&1.plugin_id, if(&1.follow_latest, do: "latest", else: &1.release_id)})
  end

  def option(editor, id, "latest"), do: editor.options[editor.latest[id]]

  def option(editor, id, value) do
    case editor.options[value] do
      %{plugin_id: ^id} = row -> row
      _ -> nil
    end
  end

  # Nil denotes an unselected plugin on either side. Unchanged selections
  # never become writes, even when a client resubmits an entire page.
  def selection(editor, selected, scope \\ :visible) do
    market = editor.market
    releases = Map.new(market.pins, &{&1.plugin_id, &1.release_id})
    options = Map.new(selected, fn {id, value} -> {id, option(editor, id, value)} end)

    original =
      case scope do
        :visible -> editor.selected
        :replace -> selections(market.pins)
        ids when is_list(ids) -> Map.take(editor.selected, ids)
      end

    ids = Enum.uniq(Map.keys(original) ++ Map.keys(selected))

    delta =
      for id <- ids, original[id] != selected[id] do
        %{
          plugin_id: id,
          from: releases[id],
          from_latest: original[id] == "latest",
          to: options[id][:release_id],
          follow_latest: selected[id] == "latest"
        }
      end

    if Enum.all?(options, fn {_id, row} -> row != nil end) do
      whole? = scope == :replace or selected == %{}
      action = {:selection, market.id, delta, whole?}
      {:ok, publication(action, market, options)}
    else
      {:error, :invalid_selection}
    end
  end

  defp publication({:selection, id, delta, whole?} = action, market, options) do
    ids = MapSet.new(delta, & &1.plugin_id)
    {removed, kept} = Enum.split_with(market.pins, &MapSet.member?(ids, &1.plugin_id))

    added =
      for item <- delta,
          row = options[item.plugin_id],
          do:
            Map.merge(row, %{market_id: id, slug: market.slug, follow_latest: item.follow_latest})

    names = MapSet.new(added ++ removed, & &1.name)
    scope = Enum.filter(market.pins, &(whole? or MapSet.member?(names, &1.name)))
    preview(action, market.pins, kept ++ added, scope, added, ids, [market.slug])
  end

  def change({:plugins, ids, enabled} = action) when is_boolean(enabled) do
    with {:ok, cast} <- Ecto.Type.cast({:array, Ecto.UUID}, List.wrap(ids)),
         unique = Enum.uniq(cast),
         members = members(from p in Plugin, where: p.id in ^unique),
         true <- unique != [] and length(members) == length(unique) do
      if enabled and Enum.any?(members, &(not &1.source_enabled)),
        do: {:error, :source_disabled},
        else: availability(action, members, nil, &%{&1 | enabled: enabled})
    else
      _ -> {:error, :not_found}
    end
  end

  def change({:source, %Source{id: id} = supplied, attrs} = action) do
    with {:ok, source} <- current_source(supplied),
         {:ok, projected} <-
           Source.changeset(source, attrs) |> Ecto.Changeset.apply_action(:validate) do
      members = members(from p in Plugin, where: p.source_id == ^id)

      availability(action, members, source, fn pin ->
        %{
          pin
          | enabled: pin.enabled and not (source.enabled and not projected.enabled),
            source_enabled: projected.enabled,
            source: projected.name,
            priority: projected.priority
        }
      end)
    end
  end

  def change({:delete_source, %Source{id: id} = supplied} = action) do
    with {:ok, source} <- current_source(supplied) do
      members = members(from p in Plugin, where: p.source_id == ^id)
      availability(action, members, source, fn _pin -> nil end)
    end
  end

  defp current_source(%Source{id: id, config_version: version}) do
    case Plugins.get_source(id) do
      nil -> {:error, :not_found}
      %Source{config_version: ^version} = source -> {:ok, source}
      _ -> {:error, :stale_source}
    end
  end

  defp members(query) do
    Repo.all(
      from p in query,
        left_join: s in Source,
        on: s.id == p.source_id,
        order_by: p.id,
        select: %{
          plugin_id: p.id,
          identity: p.identity,
          enabled: p.enabled,
          source_id: p.source_id,
          source_enabled: is_nil(p.source_id) or s.enabled,
          priority: coalesce(s.priority, 100)
        }
    )
  end

  defp availability(action, members, source, project) do
    ids = Enum.map(members, & &1.plugin_id)
    targets = MapSet.new(ids)
    releases = from r in Release, where: r.plugin_id in ^ids, select: r.id

    market_ids =
      from e in Entry, where: e.release_id in subquery(releases), select: e.marketplace_id

    pins = Repo.all(from [market: m] in Resolver.pinned(), where: m.id in subquery(market_ids))

    affected =
      for pin <- pins,
          MapSet.member?(targets, pin.plugin_id),
          into: MapSet.new(),
          do: {pin.slug, pin.name}

    scope = Enum.filter(pins, &MapSet.member?(affected, {&1.slug, &1.name}))

    projected =
      Enum.map(scope, fn pin ->
        if MapSet.member?(targets, pin.plugin_id), do: project.(pin), else: pin
      end)

    markets = scope |> Enum.map(& &1.slug) |> Enum.uniq() |> Enum.sort()

    result =
      preview(action, scope, Enum.reject(projected, &is_nil/1), scope, members, targets, markets)

    versions =
      if match?({:delete_source, _}, action), do: Repo.all(order_by(releases, :id)), else: []

    settings =
      source && Map.take(source, [:id, :config_version])

    {:ok, put_in(result, [:baseline, :source], {settings, versions})}
  end

  defp preview(action, before, proposed, scope, targets, ids, markets) do
    current = Resolver.resolve(before)
    pins = Resolver.resolve(proposed)
    changes = changes(current, pins)

    affected =
      for change <- changes,
          pin <- [change.before, change.after],
          pin,
          into: ids,
          do: pin.plugin_id

    assignments = assignments(MapSet.to_list(affected))

    baseline = %{
      pins: Resolver.resolve(scope) |> Enum.map(&fingerprint/1),
      targets: Enum.map(targets, &fingerprint/1) |> Enum.sort(),
      assignments: assignments
    }

    %{
      action: action,
      markets: markets,
      changes: changes,
      pins: pins,
      current: current,
      assignments: assignments,
      baseline: baseline
    }
  end

  defp fingerprint(pin) do
    Map.take(pin, [
      :market_id,
      :plugin_id,
      :release_id,
      :follow_latest,
      :identity,
      :name,
      :source_id,
      :enabled,
      :source_enabled,
      :priority,
      :state
    ])
  end

  defp assignments([]), do: []

  defp assignments(ids) do
    Repo.all(
      from i in Installation,
        where: i.plugin_id in ^ids,
        order_by: i.id,
        select: map(i, [:id, :target, :plugin_id, :desired_release_id, :enabled, :generation])
    )
  end

  defp changes(before, proposed) do
    old = winners(before)
    new = winners(proposed)

    for {slug, name} = key <- Enum.sort(Enum.uniq(Map.keys(old) ++ Map.keys(new))),
        kind = kind(old[key], new[key]) do
      %{slug: slug, name: name, kind: kind, before: old[key], after: new[key]}
    end
  end

  defp winners(pins) do
    for pin <- pins, pin.state == :active, into: %{}, do: {{pin.slug, pin.name}, pin}
  end

  defp kind(nil, _), do: :added
  defp kind(_, nil), do: :removed
  defp kind(%{plugin_id: p}, %{plugin_id: q}) when p != q, do: :source_changed
  defp kind(%{release_id: r}, %{release_id: s}) when r != s, do: :version_changed

  defp kind(%{follow_latest: before}, %{follow_latest: after_mode}) when before != after_mode,
    do: :mode_changed

  defp kind(_, _), do: nil

  def apply_change(preview, revoke?) when is_boolean(revoke?) do
    Repo.transact(fn ->
      lock(preview)

      with {:ok, current} <- refresh(preview.action) do
        if current.baseline == preview.baseline and valid_delta?(current),
          do: commit(preview.action, revoke?),
          else: {:error, {:conflict, current}}
      end
    end)
  end

  # A refreshed conflict is informational. It cannot itself authorize a stale
  # delta whose expected old pin is gone or whose new version is unavailable.
  defp valid_delta?(%{action: {:selection, _, delta, _}, current: current, pins: pins}) do
    from = Map.new(current, &{&1.plugin_id, {&1.release_id, &1.follow_latest}})
    to = Map.new(pins, &{&1.plugin_id, {&1.release_id, &1.follow_latest}})

    Enum.all?(delta, fn item ->
      {item.from, item.from_latest} == Map.get(from, item.plugin_id, {nil, false}) and
        {item.to, item.follow_latest} == Map.get(to, item.plugin_id, {nil, false})
    end)
  end

  defp valid_delta?(_), do: true

  # Sources precede members as in sync, import and source disable. Lock peers
  # of the affected names too, so a priority update cannot race the recheck.
  defp lock(%{baseline: base, action: action}) do
    rows = base.pins ++ base.targets
    source_ids = Enum.map(rows, & &1.source_id)

    source_ids =
      case action do
        {:source, source, _} -> [source.id | source_ids]
        {:delete_source, source} -> [source.id | source_ids]
        _ -> source_ids
      end

    market_ids =
      case action do
        {:selection, id, _, _} -> [id]
        _ -> Enum.map(base.pins, & &1.market_id)
      end

    lock_ids(Source, source_ids)
    lock_ids(Plugin, Enum.map(rows, & &1.plugin_id))
    lock_ids(Marketplace, market_ids)
    lock_ids(Installation, Enum.map(base.assignments, & &1.id))
  end

  defp lock_ids(schema, ids) do
    case ids |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        :ok

      keys ->
        Repo.all(
          from item in schema,
            where: item.id in ^keys,
            order_by: item.id,
            lock: "FOR UPDATE",
            select: item.id
        )
    end
  end

  defp refresh({:selection, id, delta, _} = action) do
    case Repo.get(Marketplace, id) do
      nil ->
        {:error, :not_found}

      market ->
        market = %{market | pins: Resolver.pins_for([id])}
        options = Map.new(Resolver.selection_options(delta), &{&1.plugin_id, &1})

        {:ok, publication(action, market, options)}
    end
  end

  defp refresh(action), do: change(action)

  defp commit({:selection, id, delta, _}, _) do
    removed = for item <- delta, item.from, do: item.plugin_id

    added =
      for item <- delta, item.to do
        %{marketplace_id: id, release_id: item.to, follow_latest: item.follow_latest}
      end

    Repo.delete_all(
      from entry in Entry,
        join: release in Release,
        on: release.id == entry.release_id,
        where: entry.marketplace_id == ^id and release.plugin_id in ^removed
    )

    Repo.insert_all(Entry, added)
    {:ok, Repo.get!(Marketplace, id)}
  end

  defp commit({:plugins, ids, enabled}, _), do: Plugins.set_enabled(ids, enabled)
  defp commit({:source, source, attrs}, _), do: Plugins.update_source(source, attrs)

  defp commit({:delete_source, source}, revoke?),
    do: Plugins.delete_source(source, revoke: revoke?)
end
