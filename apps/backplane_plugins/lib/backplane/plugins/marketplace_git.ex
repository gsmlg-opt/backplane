defmodule Backplane.Plugins.MarketplaceGit do
  @moduledoc """
  Read-only Git smart HTTP for a marketplace's selected releases.

  Each request materializes a temporary bare repository. Stable input order, file
  modes, and a fixed commit identity/date let Git negotiate the same object ID
  across HTTP requests and replicas. No package files are checked out.
  """
  alias Backplane.Plugins.{Codex, Git, Marketplaces}

  @max_request_bytes 1_048_576
  @max_snapshot_bytes 134_217_728
  @max_files 50_000
  @max_result_bytes 167_772_160
  @timeout_ms 60_000
  @service_line "001e# service=git-upload-pack\n0000"

  @doc "Serve discovery or upload-pack negotiation for the releases pinned in this marketplace."
  def serve(_slug, _agent, _releases, :upload, body) when byte_size(body) > @max_request_bytes,
    do: {:error, :request_too_large}

  def serve(slug, agent, releases, action, body)
      when agent in ["codex", "cursor"] and action in [:advertise, :upload] and is_binary(body) do
    with git when is_binary(git) <- System.find_executable("git"),
         releases = Enum.sort_by(releases, & &1.plugin_id),
         {:ok, files, mapping} <-
           Codex.snapshot_releases(
             releases,
             [
               name: slug,
               max_snapshot_bytes: @max_snapshot_bytes,
               max_snapshot_files: @max_files
             ],
             &Marketplaces.artifact_by_digest(slug, &1.artifact_digest, &1.release_id)
           ) do
      files = native_files(agent, slug, files, releases)

      Git.temporary(fn directory ->
        repo = Path.join(directory, "repo.git")
        stream = Path.join(directory, "snapshot")
        request = Path.join(directory, "request")

        with :ok <- File.chmod(directory, 0o700),
             :ok <- File.write(stream, import_stream(files, mapping)),
             :ok <- File.write(request, body),
             {:ok, _} <-
               run(git, [
                 "-C",
                 directory,
                 "init",
                 "--quiet",
                 "--bare",
                 "--template=",
                 "--initial-branch=main",
                 "--object-format=sha1",
                 repo
               ]),
             {:ok, _} <- run(git, ["-C", repo, "fast-import", "--quiet", "--done"], stream) do
          upload_pack(git, repo, action, request)
        end
      end)
    else
      nil -> {:error, :git_unavailable}
      error -> error
    end
  end

  defp native_files("codex", _slug, files, _releases), do: files

  defp native_files("cursor", slug, files, releases) do
    entries =
      Enum.map(releases, fn release ->
        %{"name" => release.manifest["name"], "source" => "plugins/" <> release.plugin_id}
      end)

    manifest = %{"name" => slug, "owner" => %{"name" => "Backplane"}, "plugins" => entries}

    Map.put(
      files,
      ".cursor-plugin/marketplace.json",
      Formata.JSON.encode!(manifest, pretty: true)
    )
  end

  # fast-import handles bytes verbatim, including payloads with Git attributes,
  # executable resources, and quoted filenames. Nothing runs smudge/clean filters.
  defp import_stream(files, mapping) do
    modes =
      Map.new(
        for report <- mapping,
            {name, mode} <- report.file_modes,
            do: {report.path <> "/" <> name, mode}
      )

    changes =
      for {path, bytes} <- Enum.sort_by(files, &elem(&1, 0)) do
        mode =
          if Bitwise.band(Map.get(modes, path, 0o644), 0o100) != 0, do: "100755", else: "100644"

        [
          "M ",
          mode,
          " inline ",
          quote_path(path),
          "\ndata ",
          Integer.to_string(byte_size(bytes)),
          "\n",
          bytes,
          "\n"
        ]
      end

    [
      "commit refs/heads/main\ncommitter Backplane <backplane@localhost> 0 +0000\ndata 11\nMarketplace\n",
      changes,
      "\ndone\n"
    ]
  end

  defp quote_path(path) do
    escaped =
      for <<byte <- path>> do
        if byte in 32..126 and byte not in [?", ?\\],
          do: byte,
          else: ["\\", byte |> Integer.to_string(8) |> String.pad_leading(3, "0")]
      end

    [?", escaped, ?"]
  end

  defp upload_pack(git, repo, :advertise, _request) do
    with {:ok, refs} <-
           run(git, ["-C", repo, "upload-pack", "--stateless-rpc", "--advertise-refs", repo]),
         do: {:ok, @service_line <> refs}
  end

  defp upload_pack(git, repo, :upload, request) do
    case run(git, ["-C", repo, "upload-pack", "--stateless-rpc", "--timeout=30", repo], request) do
      {:error, :git_failed} -> {:error, :invalid_git_request}
      result -> result
    end
  end

  # The shell only redirects a private input file, and execs the fixed argv.
  # Never inherit Git overrides for object stores, configs or upload-pack.
  defp run(git, args, input \\ "/dev/null") do
    inherited =
      for key <- Map.keys(System.get_env()),
          String.starts_with?(key, "GIT_"),
          do: {String.to_charlist(key), false}

    env =
      Map.new(inherited)
      |> Map.merge(%{
        ~c"GIT_CONFIG_GLOBAL" => ~c"/dev/null",
        ~c"GIT_CONFIG_NOSYSTEM" => ~c"1",
        ~c"GIT_TERMINAL_PROMPT" => ~c"0"
      })
      |> Map.to_list()

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        args: [
          "-c",
          ~S(input="$1"; shift; exec "$@" < "$input" 2>/dev/null),
          "backplane-git",
          input,
          git,
          "-c",
          "core.hooksPath=/dev/null",
          "-c",
          "protocol.allow=never" | args
        ],
        env: env
      ])

    try do
      collect(port, [], 0, System.monotonic_time(:millisecond) + @timeout_ms)
    after
      close_port(port)
    end
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp collect(port, acc, size, deadline) do
    receive do
      {^port, {:data, bytes}} when size + byte_size(bytes) <= @max_result_bytes ->
        collect(port, [bytes | acc], size + byte_size(bytes), deadline)

      {^port, {:data, _}} ->
        {:error, :marketplace_too_large}

      {^port, {:exit_status, 0}} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

      {^port, {:exit_status, _}} ->
        {:error, :git_failed}
    after
      max(0, deadline - System.monotonic_time(:millisecond)) -> {:error, :git_timeout}
    end
  end
end
