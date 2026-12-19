defmodule Backplane.Plugins.GitCommand do
  @moduledoc false

  @temp {__MODULE__, :workspace}
  @max_output_bytes 68_157_440
  @max_temp_bytes 536_870_912

  def run(args, env, opts) do
    with python when is_binary(python) <- System.find_executable("python3"),
         git when is_binary(git) <- System.find_executable("git") do
      {directory, budget} = Process.get(@temp, {"", @max_temp_bytes})
      directory = Keyword.get(opts, :temp_dir, directory)
      budget = Keyword.get(opts, :max_temp_bytes, budget)
      timeout = Keyword.get(opts, :timeout, 60_000)
      limit = Keyword.get(opts, :max_output_bytes, @max_output_bytes)

      argv = [
        "-I",
        "-B",
        Application.app_dir(:backplane_plugins, "priv/git_runner.py"),
        Integer.to_string(timeout),
        Integer.to_string(limit),
        Keyword.get(opts, :stdin_path, ""),
        Keyword.get(opts, :stdout_path, ""),
        directory,
        Integer.to_string(budget),
        git,
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "protocol.ext.allow=never" | args
      ]

      port =
        Port.open({:spawn_executable, python}, [
          :binary,
          :exit_status,
          args: argv,
          env: environment(env)
        ])

      try do
        collect(port, [], System.monotonic_time(:millisecond) + timeout + 2_000)
      after
        close(port)
      end
    else
      nil -> {:error, :git_unavailable}
    end
  rescue
    _ in [ArgumentError, ErlangError] -> {:error, :git_unavailable}
  end

  defp environment(overrides) do
    # Start with a clean Git context. In particular a global URL rewrite,
    # credential helper or checkout header must not authorize another host.
    inherited = for {key, _} <- System.get_env(), String.starts_with?(key, "GIT_"), do: {key, nil}

    (inherited ++
       [
         {"HOME", "/dev/null"},
         {"XDG_CONFIG_HOME", "/dev/null"},
         {"SSH_ASKPASS", nil},
         {"GIT_CONFIG_GLOBAL", "/dev/null"},
         {"GIT_CONFIG_NOSYSTEM", "1"},
         {"GIT_TERMINAL_PROMPT", "0"}
       ] ++ overrides)
    |> Map.new()
    |> Enum.map(fn {key, value} ->
      {String.to_charlist(key), if(value, do: String.to_charlist(value), else: false)}
    end)
  end

  defp collect(port, chunks, deadline) do
    receive do
      {^port, {:data, bytes}} -> collect(port, [bytes | chunks], deadline)
      {^port, {:exit_status, 0}} -> {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
      {^port, {:exit_status, 240}} -> {:error, :git_timeout}
      {^port, {:exit_status, 241}} -> {:error, :git_output_too_large}
      {^port, {:exit_status, 242}} -> {:error, :git_space_exceeded}
      {^port, {:exit_status, 243}} -> {:error, :git_unavailable}
      {^port, {:exit_status, status}} -> {:error, {:git_failed, status}}
    after
      max(0, deadline - System.monotonic_time(:millisecond)) -> {:error, :git_timeout}
    end
  end

  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  def temporary(callback, opts) do
    path = Path.join(System.tmp_dir!(), "backplane-plugin-git-" <> Ecto.UUID.generate())
    owner = self()

    # An untrappable task timeout skips after blocks. The independent janitor
    # therefore owns cleanup, also when the worker is killed mid-fetch.
    {pid, ref} =
      spawn_monitor(fn ->
        monitor = Process.monitor(owner)

        receive do
          {:DOWN, ^monitor, :process, ^owner, _} -> :ok
          :cleanup -> :ok
        end

        File.rm_rf(path)
      end)

    previous = Process.put(@temp, {path, Keyword.get(opts, :max_temp_bytes, @max_temp_bytes)})

    try do
      File.mkdir!(path)
      File.chmod!(path, 0o700)
      callback.(path)
    after
      if previous, do: Process.put(@temp, previous), else: Process.delete(@temp)
      send(pid, :cleanup)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      end
    end
  end
end
