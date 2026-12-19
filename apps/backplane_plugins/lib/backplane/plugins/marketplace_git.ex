defmodule Backplane.Plugins.MarketplaceGit do
  @moduledoc """
  Stateless smart HTTP over immutable, single-commit marketplace repositories.
  Every request resolves current winners again, including on a cache hit.
  A previous commit is never retained in a new repository's object database.
  """
  alias Backplane.Plugins.{Codex, Git, MarketplaceSnapshot}
  alias Backplane.Plugins.MarketplaceGit.{Cache, Selection}

  @max_request_bytes 1_048_576
  @max_snapshot_bytes 134_217_728
  @max_files 50_000
  @max_result_bytes 167_772_160
  @service_line "001e# service=git-upload-pack\n0000"

  @doc "Compatibility reader for callers with an exact selection."
  def serve(slug, releases, action, body) do
    serve_file(slug, action, body, &File.read/1, expected: releases)
  end

  @doc "Hand a bounded response file to a synchronous transport while holding its lease."
  def serve_file(slug, action, body, deliver, opts \\ [])

  def serve_file(_, :upload, body, _, _) when byte_size(body) > @max_request_bytes,
    do: {:error, :request_too_large}

  def serve_file(slug, action, body, deliver, opts)
      when action in [:advertise, :upload] and is_binary(body) do
    with {:ok, key, selected} <- Selection.current(slug),
         :ok <- expected(selected, opts[:expected]) do
      Cache.with_repo(
        key,
        fn repo, dir -> build(repo, dir, slug, selected) end,
        fn repo, dir ->
          output = Path.join(dir, "result")

          with :ok <- upload_pack(repo, action, body, output),
               :ok <- still_current(slug, key) do
            deliver.(output)
          end
        end,
        opts
      )
    end
  end

  defp expected(_, nil), do: :ok

  defp expected(selected, expected) do
    if Selection.identities(selected) == Selection.identities(expected),
      do: :ok,
      else: {:error, :not_found}
  end

  defp still_current(slug, key) do
    case Selection.current(slug) do
      {:ok, ^key, _} -> :ok
      _ -> {:error, :not_found}
    end
  end

  defp build(repo, dir, slug, selected) do
    stream = Path.join(dir, "snapshot")

    with :ok <- snapshot(stream, slug, selected),
         {:ok, _} <-
           git([
             "-C",
             dir,
             "init",
             "--quiet",
             "--bare",
             "--template=",
             "--initial-branch=main",
             "--object-format=sha1",
             repo
           ]),
         {:ok, _} <-
           git(["-C", repo, "fast-import", "--quiet", "--done"],
             stdin_path: stream,
             temp_dir: dir
           ),
         :ok <- File.rm(stream),
         {:ok, _} <- git(["-C", repo, "fsck", "--connectivity-only", "--no-progress"]) do
      :ok
    end
  end

  defp snapshot(stream, slug, selected) do
    with {:ok, files, mapping} <-
           Codex.snapshot_artifacts(Selection.artifacts(selected),
             name: slug,
             max_snapshot_bytes: @max_snapshot_bytes,
             max_snapshot_files: @max_files
           ),
         {:ok, files, modes} <-
           MarketplaceSnapshot.native(files, mapping, slug,
             max_files: @max_files,
             max_total_bytes: @max_snapshot_bytes
           ) do
      import_stream(stream, files, modes)
    end
  end

  # Emit each blob once. Path and mode references reproduce complete trees
  # without serializing copies of executable resources or running filters.
  defp import_stream(path, files, modes) do
    case File.open(path, [:write, :binary, :raw, :exclusive], fn io ->
           paths = files |> Map.keys() |> Enum.sort()

           with {:ok, marks} <- write_blobs(io, paths, files),
                :ok <-
                  :file.write(
                    io,
                    "commit refs/heads/main\ncommitter Backplane <backplane@localhost> 0 +0000\ndata 11\nMarketplace\n"
                  ),
                :ok <- write_paths(io, paths, files, modes, marks) do
             :file.write(io, "\ndone\n")
           end
         end) do
      {:ok, result} -> result
      error -> error
    end
  end

  defp write_blobs(io, paths, files) do
    Enum.reduce_while(paths, {:ok, %{}}, fn path, {:ok, marks} ->
      bytes = files[path]

      if Map.has_key?(marks, bytes) do
        {:cont, {:ok, marks}}
      else
        mark = Integer.to_string(map_size(marks) + 1)

        blob = [
          "blob\nmark :",
          mark,
          "\ndata ",
          Integer.to_string(byte_size(bytes)),
          "\n",
          bytes,
          "\n"
        ]

        case :file.write(io, blob) do
          :ok -> {:cont, {:ok, Map.put(marks, bytes, mark)}}
          error -> {:halt, error}
        end
      end
    end)
  end

  defp write_paths(io, paths, files, modes, marks) do
    Enum.reduce_while(paths, :ok, fn path, :ok ->
      mode =
        if Bitwise.band(Map.get(modes, path, 0o644), 0o100) != 0, do: "100755", else: "100644"

      case :file.write(io, ["M ", mode, " :", marks[files[path]], " ", quote_path(path), "\n"]) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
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

  defp upload_pack(repo, :advertise, _, output) do
    with {:ok, refs} <-
           git(["-C", repo, "upload-pack", "--stateless-rpc", "--advertise-refs", repo]) do
      File.write(output, [@service_line, refs])
    end
  end

  defp upload_pack(repo, :upload, body, output) do
    request = output <> ".request"

    with :ok <- File.write(request, body),
         {:ok, _} <-
           git(["-C", repo, "upload-pack", "--stateless-rpc", "--timeout=30", repo],
             stdin_path: request,
             stdout_path: output,
             max_output_bytes: @max_result_bytes
           ) do
      :ok
    else
      {:error, {:git_failed, _}} -> {:error, :invalid_git_request}
      error -> error
    end
  end

  defp git(args, opts \\ []) do
    opts = Keyword.merge([max_output_bytes: 65_536, timeout: 60_000], opts)

    case Git.command(["-c", "protocol.allow=never" | args], [], opts) do
      {:error, :git_space_exceeded} -> {:error, :marketplace_too_large}
      {:error, :git_output_too_large} -> {:error, :marketplace_too_large}
      result -> result
    end
  end
end
