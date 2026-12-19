defmodule Backplane.HostAgent.ShellHistory.Runtime do
  @moduledoc "Private per-account store, local socket and an optional gateway sync loop."
  use GenServer
  alias Backplane.HostAgent.{Channel, MemoryProxy}
  alias Backplane.HostAgent.Memory.Store
  alias Backplane.HostAgent.ShellHistory.{Endpoint, Local, Sync}

  @store __MODULE__.Store

  def ensure_started(%{shell_history: %{enabled: true} = cfg} = config, existing) do
    dir =
      Path.join(
        config.work_dir || Path.expand("~/.local/share/backplane/host_agent"),
        "shell_history"
      )

    opts =
      Map.to_list(cfg) ++
        [dir: dir, host_id: config.host_id, store: @store, url: config.socket_url]

    fingerprint = :crypto.hash(:sha256, :erlang.term_to_binary(opts, [:deterministic]))

    case existing do
      {^fingerprint, pid} when is_pid(pid) ->
        if Process.alive?(pid), do: {:ok, existing}, else: boot(opts, fingerprint)

      _ ->
        stop(existing)
        boot(opts, fingerprint)
    end
  end

  def ensure_started(_, existing) do
    stop(existing)
    {:ok, nil}
  end

  def stop({_, pid}) when is_pid(pid) do
    GenServer.stop(pid)
  catch
    :exit, {:noproc, _} -> :ok
    :exit, {:normal, _} -> :ok
    :exit, {:shutdown, _} -> :ok
  end

  def stop(_), do: :ok

  # Monitor the connection owner in one direction. A failed endpoint or
  # exhausted restart budget cannot bring down unrelated host services.
  defp boot(opts, fingerprint) do
    with :ok <- prepare(opts),
         {:ok, pid} <- GenServer.start(__MODULE__, {self(), opts}) do
      {:ok, {fingerprint, pid}}
    else
      _ -> {:error, :history_start_failed}
    end
  rescue
    _ -> {:error, :history_start_failed}
  end

  defp prepare(opts) do
    dir = opts[:dir]
    url = URI.parse(opts[:url])

    with true <-
           not opts[:sync] or url.scheme == "wss" or url.host in ["127.0.0.1", "::1", "localhost"],
         {user, 0} <- System.cmd("id", ["-un"]),
         true <- String.trim(user) == opts[:account],
         {uid, 0} <- System.cmd("id", ["-u"]),
         :ok <- File.mkdir_p(dir),
         {:ok, %{type: :directory, uid: owner}} <- File.lstat(dir),
         true <- Integer.to_string(owner) == String.trim(uid),
         true <- byte_size(Path.join(dir, "history.sock")) < 104 do
      File.chmod(dir, 0o700)
    else
      _ -> {:error, :history_unsafe_config}
    end
  end

  @impl true
  def init({owner, opts}) do
    Process.flag(:sensitive, true)
    ref = Process.monitor(owner)

    case Supervisor.start_link(children(opts), strategy: :rest_for_one) do
      {:ok, pid} -> {:ok, %{owner_ref: ref, supervisor: pid}}
      {:error, _} -> {:stop, :history_start_failed}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{owner_ref: ref} = state),
    do: {:stop, :normal, state}

  @impl true
  def terminate(_, state), do: Supervisor.stop(state.supervisor)

  defp children(opts) do
    store = opts[:store]

    children = [
      {Store, database: Path.join(opts[:dir], "history.db"), name: store, pool_size: 1},
      %{id: Local, start: {__MODULE__, :migrate, [store, opts]}},
      {Task.Supervisor, name: __MODULE__.Tasks, max_children: 8},
      %{
        id: Endpoint,
        start: {Task, :start_link, [fn -> Endpoint.listen(opts) end]},
        restart: :permanent
      }
    ]

    sync =
      if opts[:sync],
        do: [%{id: Sync, start: {Task, :start_link, [fn -> loop(opts) end]}, restart: :permanent}],
        else: []

    children ++ sync
  end

  def migrate(store, opts) do
    case Local.init(store, opts) do
      :ok -> :ignore
      _ -> {:error, :history_store_unavailable}
    end
  end

  defp loop(opts) do
    Process.flag(:sensitive, true)
    Sync.run(opts[:store], &request/2, opts)
    Process.sleep(10_000)
    loop(opts)
  end

  def request(event, payload) do
    with channel when is_pid(channel) <- MemoryProxy.channel(),
         true <- Process.alive?(channel) do
      case Channel.push(channel, event, payload, 5000) do
        {:ok, response} when is_map(response) ->
          {:ok, response}

        {:error, %{"code" => code}} when code in ["unauthorized", "forbidden"] ->
          {:error, :forbidden}

        {:error, %{"code" => "unsupported_protocol"}} ->
          {:error, :unsupported}

        _ ->
          {:error, :offline}
      end
    else
      _ -> {:error, :offline}
    end
  catch
    :exit, _ -> {:error, :offline}
  end
end
