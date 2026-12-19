defmodule Backplane.Plugins.MarketplaceGitCacheTest do
  use ExUnit.Case, async: false
  alias Backplane.Plugins.MarketplaceGit.Cache

  test "a failed or killed builder cannot publish partial data or block a retry" do
    cache = cache(max_builds: 1)
    parent = self()

    failure = fn repo, dir ->
      :ok = build(repo, dir)
      send(parent, {:failed, dir})
      {:error, :git_timeout}
    end

    assert {:error, :git_timeout} = Cache.with_repo(:tree, failure, &read/2, cache: cache)
    assert_received {:failed, dir}
    refute File.exists?(dir)

    stalled = fn repo, dir ->
      :ok = build(repo, dir)
      send(parent, {:building, dir})

      receive do
        :finish -> :ok
      end
    end

    pid = spawn(fn -> Cache.with_repo(:tree, stalled, &read/2, cache: cache) end)
    assert_receive {:building, dir}, 2_000
    assert File.exists?(dir)

    for key <- [:tree, :other] do
      assert {:error, :marketplace_busy} =
               Cache.with_repo(key, &build/2, &read/2, cache: cache, wait_ms: 20)
    end

    Process.exit(pid, :kill)
    assert {:ok, "pack"} = Cache.with_repo(:tree, &build/2, &read/2, cache: cache)
    refute File.exists?(dir)
  end

  test "the disk budget cannot evict an active reader and response failure releases its lease" do
    cache = cache(max_bytes: 4, max_entries: 2)
    parent = self()

    read = fn repo, dir ->
      send(parent, {:leased, repo, dir})

      receive do
        :disconnect -> raise "connection lost"
      end
    end

    task =
      Task.async(fn ->
        assert_raise RuntimeError, "connection lost", fn ->
          Cache.with_repo(:tree, &build/2, read, cache: cache)
        end
      end)

    assert_receive {:leased, first, dir}, 2_000
    assert {:error, :marketplace_busy} = Cache.with_repo(:other, &build/2, &read/2, cache: cache)
    assert File.exists?(first)
    send(task.pid, :disconnect)
    Task.await(task)
    refute File.exists?(dir)
    assert {:ok, "pack"} = Cache.with_repo(:other, &build/2, &read/2, cache: cache)
    refute File.exists?(first)
  end

  test "disabling reuse keeps normal admission and cleans up after every response" do
    cache = cache(enabled: false)

    for _ <- 1..2 do
      path = Cache.with_repo(:tree, &build/2, fn repo, _ -> repo end, cache: cache)
      refute File.exists?(path)
    end
  end

  test "idle expiration removes a published repository and permits a fresh build" do
    cache = cache(ttl_ms: 30)
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:backplane, :plugins, :marketplace_git, :cache],
        &__MODULE__.event/4,
        {self(), cache}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    path = Cache.with_repo(:tree, &build/2, fn repo, _ -> repo end, cache: cache)
    assert_receive :evict, 2_000
    refute File.exists?(path)
    assert {:ok, "pack"} = Cache.with_repo(:tree, &build/2, &read/2, cache: cache)
    assert_received :build
    assert_received :build
  end

  def event(_, _, %{action: action}, {parent, cache}) when self() == cache,
    do: send(parent, action)

  def event(_, _, _, _), do: :ok

  defp cache(opts), do: start_supervised!({Cache, Keyword.put(opts, :name, nil)})

  defp build(repo, _dir) do
    File.mkdir!(repo)
    File.write(Path.join(repo, "data"), "pack")
  end

  defp read(repo, _dir), do: File.read(Path.join(repo, "data"))
end
