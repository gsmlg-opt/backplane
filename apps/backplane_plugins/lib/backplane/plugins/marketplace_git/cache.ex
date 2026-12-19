defmodule Backplane.Plugins.MarketplaceGit.Cache do
  @moduledoc """
  Node-local cache of immutable, verified bare repositories.

  Calls reserve a monitored lease. Git, queries and HTTP writes run in the
  request process, outside the coordinator. A lease covers the request's
  private scratch directory and pins the repository until delivery ends.
  """
  use GenServer

  @defaults [
    enabled: true,
    max_builds: 2,
    max_requests: 8,
    max_entries: 32,
    max_bytes: 536_870_912,
    ttl_ms: 300_000
  ]

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Build once in a private directory and hold the lease through the response callback."
  def with_repo(key, build, serve, opts \\ []) do
    server = Keyword.get(opts, :cache, __MODULE__)
    deadline = now() + Keyword.get(opts, :wait_ms, 15_000)

    with {:ok, ref, dir, repo} <- checkout(server, key, deadline) do
      try do
        with {:ok, repo} <- ensure_repo(repo, server, ref, dir, build) do
          serve.(repo, dir)
        end
      after
        GenServer.call(server, {:release, ref})
      end
    end
  end

  defp checkout(server, key, deadline) do
    case GenServer.call(server, {:checkout, key, deadline}) do
      :wait ->
        Process.sleep(min(50, max(0, deadline - now())))
        checkout(server, key, deadline)

      result ->
        result
    end
  end

  defp ensure_repo(nil, server, ref, dir, build) do
    repo = Path.join(dir, "repo.git")

    with :ok <- build.(repo, dir),
         {:ok, size} <- directory_size(repo) do
      GenServer.call(server, {:publish, ref, size})
    end
  end

  defp ensure_repo(repo, _, _, _, _), do: {:ok, repo}

  @impl true
  def init(opts) do
    limits =
      @defaults
      |> Keyword.merge(Application.get_env(:backplane_plugins, __MODULE__, []))
      |> Keyword.merge(opts)
      |> Map.new()

    root = Path.join(System.tmp_dir!(), "backplane-markets-" <> Ecto.UUID.generate())
    :ok = private_dir(root)
    # Even a forced coordinator restart must dispose of its private root.
    owner = self()

    spawn(fn ->
      monitor = Process.monitor(owner)

      receive do
        {:DOWN, ^monitor, :process, ^owner, _} -> File.rm_rf(root)
      end
    end)

    schedule_sweep(limits)
    {:ok, %{root: root, limits: limits, leases: %{}, entries: %{}, builds: %{}}}
  end

  @impl true
  def handle_call({:checkout, key, deadline}, {pid, _}, state) do
    state = expire(state)
    entry = Map.get(state.entries, key)

    cond do
      now() >= deadline ->
        {:reply, {:error, :marketplace_busy}, state}

      map_size(state.leases) >= state.limits.max_requests or Map.has_key?(state.builds, key) ->
        {:reply, :wait, state}

      entry && entry.expires_at <= now() ->
        {:reply, :wait, state}

      is_nil(entry) and map_size(state.builds) >= state.limits.max_builds ->
        {:reply, :wait, state}

      true ->
        reserve(state, key, entry, pid)
    end
  end

  def handle_call({:publish, ref, size}, _, state) do
    case Map.fetch(state.leases, ref) do
      {:ok, %{key: key} = lease} when :erlang.map_get(key, state.builds) == ref ->
        publish(state, lease, size)

      _ ->
        {:reply, {:error, :marketplace_unavailable}, state}
    end
  end

  def handle_call({:release, ref}, _, state), do: {:reply, :ok, release(state, ref)}

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state), do: {:noreply, release(state, ref)}

  def handle_info(:sweep, state) do
    schedule_sweep(state.limits)
    {:noreply, expire(state)}
  end

  defp reserve(state, key, entry, pid) do
    dir = Path.join(state.root, Ecto.UUID.generate())

    case private_dir(dir) do
      :ok ->
        ref = Process.monitor(pid)
        state = put_in(state, [:leases, ref], %{key: key, dir: dir})

        state =
          if entry do
            metric(:hit)
            put_in(state, [:entries, key, :used_at], now())
          else
            metric(:build)
            put_in(state, [:builds, key], ref)
          end

        {:reply, {:ok, ref, dir, entry && entry.path}, state}

      error ->
        {:reply, error, state}
    end
  end

  defp publish(state, _, size) when size > state.limits.max_bytes,
    do: {:reply, {:error, :marketplace_too_large}, state}

  defp publish(state, %{key: key, dir: dir}, size) do
    state = make_space(state, size)
    path = Path.join(state.root, Ecto.UUID.generate() <> ".git")

    with true <- fits?(state, size),
         :ok <- File.rename(Path.join(dir, "repo.git"), path) do
      ttl = if state.limits.enabled, do: state.limits.ttl_ms, else: 0
      entry = %{path: path, size: size, used_at: now(), expires_at: now() + ttl}
      state = put_in(state, [:entries, key], entry)
      {:reply, {:ok, path}, %{state | builds: Map.delete(state.builds, key)}}
    else
      false -> {:reply, {:error, :marketplace_busy}, state}
      error -> {:reply, error, state}
    end
  end

  defp release(state, ref) do
    case Map.pop(state.leases, ref) do
      {nil, _} ->
        state

      {%{dir: dir, key: key}, leases} ->
        Process.demonitor(ref, [:flush])
        File.rm_rf(dir)
        expire(%{state | leases: leases, builds: Map.delete(state.builds, key)})
    end
  end

  defp make_space(state, size) do
    state.entries
    |> Enum.sort_by(fn {_, entry} -> entry.used_at end)
    |> Enum.reduce_while(state, fn {key, _}, acc ->
      if fits?(acc, size), do: {:halt, acc}, else: {:cont, evict(acc, key)}
    end)
  end

  defp fits?(state, size) do
    map_size(state.entries) < state.limits.max_entries and
      Enum.reduce(state.entries, size, fn {_, entry}, sum -> sum + entry.size end) <=
        state.limits.max_bytes
  end

  defp expire(state) do
    Enum.reduce(state.entries, state, fn {key, entry}, acc ->
      if entry.expires_at <= now(), do: evict(acc, key), else: acc
    end)
  end

  defp evict(state, key) do
    if Enum.any?(state.leases, fn {_, lease} -> lease.key == key end) do
      state
    else
      case File.rm_rf(state.entries[key].path) do
        {:ok, _} ->
          metric(:evict)
          %{state | entries: Map.delete(state.entries, key)}

        {:error, _, _} ->
          state
      end
    end
  end

  defp directory_size(path) do
    with {:ok, files} <- File.ls(path) do
      Enum.reduce_while(files, {:ok, 0}, fn name, {:ok, size} ->
        case file_size(Path.join(path, name)) do
          {:ok, bytes} -> {:cont, {:ok, size + bytes}}
          error -> {:halt, error}
        end
      end)
    end
  end

  defp file_size(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory}} -> directory_size(path)
      {:ok, %{type: :regular, size: size}} -> {:ok, size}
      _ -> {:error, :invalid_repository}
    end
  end

  defp private_dir(path) do
    with :ok <- File.mkdir(path), do: File.chmod(path, 0o700)
  end

  defp schedule_sweep(limits),
    do: Process.send_after(self(), :sweep, max(10, min(limits.ttl_ms, 60_000)))

  defp now, do: System.monotonic_time(:millisecond)

  defp metric(action) do
    :telemetry.execute([:backplane, :plugins, :marketplace_git, :cache], %{count: 1}, %{
      action: action
    })
  end
end
