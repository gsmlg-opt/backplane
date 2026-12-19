defmodule Backplane.Plugins.MarketplaceGitQueryTest do
  use ExUnit.Case, async: false
  alias Backplane.{Plugins, Repo}
  alias Backplane.PluginProtocol.Manifest
  alias Backplane.Plugins.{Codex, MarketplaceGit, Marketplaces}
  alias Backplane.Plugins.MarketplaceGit.Cache
  alias Ecto.Adapters.SQL.Sandbox

  @cache [:backplane, :plugins, :marketplace_git, :cache]
  @rank [:backplane, :plugins, :marketplace_git, :rank]
  @sql [:backplane, :repo, :query]

  @tag timeout: 120_000
  test "1, 20 and 100 winners cost two resolution statements plus bounded batches on cold reads" do
    BackplaneDataCase.setup_sandbox(Repo, %{async: false})
    cache = start_supervised!({Cache, name: nil})
    ids = for n <- 1..100, do: candidate("plugin-#{n}", %{}).id

    for {n, batches} <- [{1, 1}, {20, 1}, {100, 5}] do
      slug = "size-#{n}"
      {:ok, _} = Marketplaces.create(%{slug: slug, release_ids: Enum.take(ids, n)})

      # Replay the old catalog + per-item digest reader on the same pins.
      assert {queries, rankings, ^n, 0} =
               measure(cache, fn ->
                 {:ok, selected} = Marketplaces.catalog(slug)

                 assert {:ok, _, _} =
                          Codex.snapshot_releases(
                            selected,
                            [name: slug],
                            &Marketplaces.artifact_by_digest(
                              slug,
                              &1.artifact_digest,
                              &1.release_id
                            )
                          )
               end)

      assert queries == n + 2
      assert rankings == n + 1

      read = fn ->
        assert {:ok, _} =
                 MarketplaceGit.serve_file(slug, :advertise, "", &File.read/1, cache: cache)
      end

      assert measure(cache, read) == {2 + batches, 2, batches, 1}
      assert measure(cache, read) == {2, 2, 0, 0}
    end
  end

  test "a pair over the archive byte budget is split even below the row limit" do
    BackplaneDataCase.setup_sandbox(Repo, %{async: false})
    ids = for n <- 1..2, do: candidate("large-#{n}", %{}).id
    {:ok, _} = Marketplaces.create(%{slug: "bytes", release_ids: ids})
    {:ok, _, rows} = MarketplaceGit.Selection.current("bytes")

    # Plan the two queries using large declared sizes. SQL must reject the
    # changed lengths before returning either archive.
    large = Enum.map(rows, &%{&1 | artifact_bytes: 17_000_000})

    assert measure(nil, fn ->
             results = large |> MarketplaceGit.Selection.artifacts() |> Enum.to_list()
             assert [{_, {:error, :not_found}}, {_, {:error, :not_found}}] = results
           end) == {2, 0, 2, 0}
  end

  test "concurrent discovery uses one build and a single batch across independent connections" do
    {market, cache} = committed_market()
    pause_on_resolution()

    assert measure(cache, fn ->
             tasks = for _ <- 1..4, do: discover(market.slug, cache)
             release_all(tasks)
             release_all(tasks)
             results = Enum.map(tasks, &Task.await(&1, 20_000))
             assert [{:ok, <<"001e#", _::binary>>}] = Enum.uniq(results)
           end) == {9, 8, 1, 1}
  end

  test "withdrawing a pin while building prevents delivery even when the old repository is ready" do
    {market, cache} = committed_market()
    pause_on_resolution()
    task = discover(market.slug, cache)
    release_all([task])
    pid = task.pid
    assert_receive {:resolving, ^pid}, 20_000
    assert {:ok, _} = Marketplaces.update(market, %{release_ids: []})
    send(pid, :resolve)
    assert {:error, :not_found} = Task.await(task)
  end

  defp measure(cache, run) do
    counters = :counters.new(4, [])
    handler = make_ref()
    :ok = :telemetry.attach_many(handler, [@cache, @sql], &__MODULE__.count/4, {counters, cache})

    try do
      run.()
      List.to_tuple(for n <- 1..4, do: :counters.get(counters, n))
    after
      :telemetry.detach(handler)
    end
  end

  def count(@sql, _, %{query: sql}, {counters, _}) when is_binary(sql) do
    if String.contains?(sql, ["plugin_marketplaces", "plugin_releases"]) do
      :counters.add(counters, 1, 1)
      if sql =~ "DISTINCT ON", do: :counters.add(counters, 2, 1)
      if sql =~ ~s(."artifact" FROM), do: :counters.add(counters, 3, 1)
    end
  end

  def count(@cache, _, %{action: :build}, {counters, cache}) when self() == cache,
    do: :counters.add(counters, 4, 1)

  def count(_, _, _, _), do: :ok

  defp pause_on_resolution do
    handler = make_ref()
    :ok = :telemetry.attach(handler, @rank, &__MODULE__.pause/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def pause(_, _, _, parent) do
    send(parent, {:resolving, self()})

    receive do
      :resolve -> :ok
    after
      20_000 -> raise "selection was not released"
    end
  end

  defp release_all(tasks) do
    for %{pid: pid} <- tasks do
      assert_receive {:resolving, ^pid}, 20_000
    end

    Enum.each(tasks, &send(&1.pid, :resolve))
  end

  defp discover(slug, cache) do
    Task.async(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        MarketplaceGit.serve_file(slug, :advertise, "", &File.read/1, cache: cache)
      end)
    end)
  end

  defp committed_market do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    slug = "git-" <> Ecto.UUID.generate()
    {:ok, source} = Plugins.create_source(%{name: slug, url: "https://example.test/#{slug}.git"})
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Plugins.delete_source(source) end) end)

    release = candidate("entry", %{source_id: source.id, publisher: slug})
    {:ok, market} = Marketplaces.create(%{slug: slug, release_ids: [release.id]})

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        slug |> Marketplaces.get_by_slug!() |> Marketplaces.delete()
      end)
    end)

    {market, start_supervised!({Cache, name: nil})}
  end

  defp candidate(name, attrs) do
    files = %{
      "plugin.json" => Formata.JSON.encode!(%{"$schema" => Manifest.schema(), "name" => name})
    }

    {:ok, release} = Plugins.import_files(files, attrs)
    release
  end
end
