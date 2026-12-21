defmodule Backplane.Plugins.Marketplaces do
  @moduledoc "Operator-curated marketplaces that publish selected local releases independently of channels."
  import Ecto.Query
  alias Backplane.{Plugins, Repo}
  alias Backplane.Plugins.{Channel, Marketplace, Plugin, Release, Source}
  alias Backplane.Plugins.Marketplace.{Entry, Preview, Resolver}

  def list do
    markets = Repo.all(from m in Marketplace, order_by: m.slug)
    pins = Resolver.pins_for(Enum.map(markets, & &1.id)) |> Enum.group_by(& &1.market_id)
    Enum.map(markets, &with_pins(&1, Map.get(pins, &1.id, [])))
  end

  def backplane!, do: get_by_slug!("backplane")
  def get_by_slug!(slug), do: Marketplace |> Repo.get_by!(slug: slug) |> with_pins()

  defp with_pins(market), do: with_pins(market, Resolver.pins_for([market.id]))

  defp with_pins(market, pins) do
    entries =
      for pin <- pins do
        %Entry{
          marketplace_id: market.id,
          release_id: pin.release_id,
          follow_latest: pin.follow_latest
        }
      end

    %{market | release_ids: Enum.map(pins, & &1.release_id), entries: entries, pins: pins}
  end

  def choices, do: Resolver.choices(Resolver.options())
  defdelegate release_states(release_ids), to: Resolver

  @doc "Capture the original pins and eligible exact versions for a server-side editor."
  defdelegate editor(market), to: Preview
  defdelegate selection_option(editor, id, value), to: Preview, as: :option

  @doc "Preview checked plugin IDs mapped to a release ID or `latest`, preserving hidden pins."
  defdelegate preview_selection(editor, selected), to: Preview, as: :selection

  @doc "Preview plugin availability, source edits or source deletion across affected markets."
  defdelegate preview_change(action), to: Preview, as: :change

  @doc "Recheck a server-held preview under locks, then commit only the reviewed change."
  def apply_change(preview, opts \\ []) do
    case Preview.apply_change(preview, Keyword.get(opts, :revoke, false)) do
      {:ok, %Marketplace{} = saved} -> notify({:ok, with_pins(saved)}, preview.markets)
      {:ok, _} = success -> notify(success, preview.markets)
      error -> error
    end
  end

  def create(attrs) do
    changeset = Marketplace.changeset(%Marketplace{}, attrs)

    with {:ok, market} <- Ecto.Changeset.apply_action(changeset, :validate),
         {:ok, rows} <- selected_plugins(market.release_ids, changeset, nil),
         {:ok, saved} <-
           insert_market(changeset, Enum.map(rows, & &1.plugin_id), market.release_ids) do
      notify({:ok, with_pins(saved)}, [saved.slug])
    end
  end

  defp insert_market(changeset, ids, releases) do
    Repo.transact(fn ->
      source_ids = from p in Plugin, where: p.id in ^ids, select: p.source_id

      Repo.all(
        from s in Source,
          where: s.id in subquery(source_ids),
          order_by: s.id,
          lock: "FOR SHARE",
          select: s.id
      )

      Repo.all(
        from p in Plugin, where: p.id in ^ids, order_by: p.id, lock: "FOR SHARE", select: p.id
      )

      with {:ok, _} <- selected_plugins(releases, changeset, nil),
           {:ok, saved} <- Repo.insert(changeset) do
        Repo.insert_all(Entry, Enum.map(releases, &%{marketplace_id: saved.id, release_id: &1}))
        {:ok, saved}
      end
    end)
  end

  def update(%Marketplace{} = market, attrs), do: save(market, attrs, :replace)

  @doc "Replace choices offered by an editor while preserving unedited and hidden pins."
  def update_selection(%Marketplace{} = market, release_ids, editable_plugin_ids),
    do: save(market, %{release_ids: release_ids}, editable_plugin_ids)

  defp save(market, attrs, scope) do
    market = if is_nil(market.pins), do: with_pins(market), else: market
    changeset = Marketplace.changeset(market, attrs)

    with {:ok, proposed} <- Ecto.Changeset.apply_action(changeset, :validate),
         {:ok, rows} <- selected_plugins(proposed.release_ids, changeset, scope),
         selected = Map.new(rows, &{&1.plugin_id, &1.release_id}),
         {:ok, preview} <- Preview.selection(Preview.editor(market, rows), selected, scope) do
      apply_change(preview)
    end
  end

  defp selected_plugins(ids, changeset, scope) when is_list(ids) do
    rows =
      Repo.all(
        from [release: r] in Resolver.available(Resolver.candidates()), where: r.id in ^ids
      )

    cond do
      length(rows) != length(ids) or
          (is_list(scope) and Enum.any?(rows, &(&1.plugin_id not in scope))) ->
        invalid(changeset, "select distinct available releases")

      length(Enum.uniq_by(rows, & &1.plugin_id)) != length(ids) ->
        invalid(changeset, "select one release per plugin")

      true ->
        {:ok, rows}
    end
  end

  defp selected_plugins(_, changeset, _), do: invalid(changeset, "expected a list of releases")

  defp invalid(changeset, message),
    do: {:error, Ecto.Changeset.add_error(changeset, :release_ids, message)}

  def delete(%Marketplace{slug: "backplane"}), do: {:error, :built_in}

  def delete(%Marketplace{} = market),
    do: notify(Repo.delete(market, allow_stale: true), [market.slug])

  # No archive build or cache eviction is on the critical path. All readers
  # independently re-evaluate the current publication before returning bytes.
  defp notify({:ok, _} = result, slugs) do
    unless Repo.in_transaction?() or slugs == [] do
      Backplane.PubSubBroadcaster.broadcast_marketplaces_changed(slugs)
    end

    result
  end

  defp notify(error, _slugs), do: error

  defp pinned_releases(slug), do: from([market: m] in Resolver.pinned(), where: m.slug == ^slug)

  @doc "Rank the complete market before applying release or digest filters."
  def preferred_release_ids(slug, nil), do: Resolver.preferred_ids(pinned_releases(slug))

  def preferred_release_ids(slug, market_id) do
    pinned_releases(slug)
    |> where([market: m], m.id == ^market_id)
    |> Resolver.preferred_ids()
  end

  defp descriptors(query) do
    winners = Resolver.preferred_ids(query)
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
      from [release: r] in Resolver.candidates(),
        join: c in Channel,
        on: c.release_id == r.id,
        where: c.name == ^channel

    query = if plugin_ids, do: where(query, [plugin: p], p.id in ^plugin_ids), else: query
    descriptors(query)
  end

  @doc "Read a digest currently published by this marketplace, optionally requiring its exact pin."
  def artifact_by_digest(slug, digest, release_id \\ nil) do
    winners = preferred_release_ids(slug, nil)

    query =
      from r in Release,
        where: r.id in subquery(winners) and r.artifact_digest == ^digest,
        select: r.artifact,
        limit: 1

    query = if release_id, do: where(query, [r], r.id == ^release_id), else: query
    Plugins.verify_artifact(Repo.one(query), digest)
  end
end
