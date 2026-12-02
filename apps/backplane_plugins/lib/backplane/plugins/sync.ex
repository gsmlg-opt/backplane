defmodule Backplane.Plugins.Sync do
  @moduledoc "Synchronizes repositories and whole marketplaces from pinned commits with per-entry diagnostics."
  import Ecto.Query
  alias Backplane.OutboundProxies
  alias Backplane.Plugins
  alias Backplane.Plugins.{Git, Source}
  alias Backplane.Repo

  @sync_timeout :timer.minutes(30)
  @marketplace_paths [
    ".agents/plugins/marketplace.json",
    ".cursor-plugin/marketplace.json",
    ".claude-plugin/marketplace.json",
    ".grok-plugin/marketplace.json",
    ".agy-plugin/marketplace.json",
    ".sigma-plugin/marketplace.json",
    ".synapsis-plugin/marketplace.json"
  ]

  def run(source_id, opts \\ []) do
    with {:ok, id} <- Ecto.UUID.cast(source_id) do
      case Repo.transact(fn -> sync(id, opts) end, timeout: @sync_timeout) do
        {:ok, result} -> result
        error -> error
      end
    else
      :error -> {:error, :not_found}
    end
  end

  defp synchronize(%Source{kind: "marketplace"} = source, adapter, opts) do
    paths = if source.path in [nil, ""], do: @marketplace_paths, else: [source.path]
    index_opts = Keyword.merge(opts, paths: paths, max_total_bytes: 2_097_152)

    with {:ok, commit, files, _modes} <-
           fetch_snapshot(adapter, source.url, source.ref, index_opts),
         {:ok, entries} <- entries(source, files) do
      snapshots = local_snapshots(source, commit, entries, adapter, opts)

      prepare_entries(
        source,
        commit,
        %{},
        %{},
        entries,
        adapter,
        Keyword.put(opts, :local_snapshots, snapshots)
      )
    end
  end

  defp synchronize(source, adapter, opts) do
    with {:ok, commit, files, modes} <- fetch_snapshot(adapter, source.url, source.ref, opts) do
      prepare_entries(source, commit, files, modes, [%{"path" => source.path}], adapter, opts)
    end
  end

  defp local_snapshots(source, commit, entries, adapter, opts) do
    paths =
      for %{"source" => origin} <- entries,
          path = local_path(origin),
          is_binary(path),
          {:ok, normalized} <- [normalize_path(path)],
          uniq: true,
          do: normalized

    case paths do
      [] ->
        %{}

      _ ->
        if function_exported?(adapter, :snapshots_with_metadata, 4) do
          case adapter.snapshots_with_metadata(source.url, commit, paths, opts) do
            {:ok, ^commit, snapshots} -> snapshots
            {:ok, _, _} -> Map.new(paths, &{&1, {:error, :catalog_commit_mismatch}})
            {:error, _} = error -> Map.new(paths, &{&1, error})
          end
        else
          Map.new(paths, fn path ->
            result =
              case fetch_snapshot(
                     adapter,
                     source.url,
                     commit,
                     Keyword.put(opts, :path_prefix, path)
                   ) do
                {:ok, ^commit, files, modes} -> {:ok, files, modes}
                {:ok, _, _, _} -> {:error, :catalog_commit_mismatch}
                error -> error
              end

            {path, result}
          end)
        end
    end
  end

  defp local_path(path) when is_binary(path), do: path
  defp local_path(%{"source" => "local", "path" => path}), do: path
  defp local_path(%{"type" => "local", "path" => path}), do: path
  defp local_path(_), do: nil

  defp sync(id, opts) do
    # Only other syncs take this lock. Operators can edit or delete the source during Git I/O.
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["plugin-sync:" <> id],
      timeout: @sync_timeout
    )

    with {:ok, source} <- enabled_source(Repo.get(Source, id)) do
      now = DateTime.utc_now()
      adapter = Keyword.get(opts, :adapter, Git)

      result =
        with {:ok, proxy_url} <- OutboundProxies.url(source) do
          synchronize(
            source,
            adapter,
            Keyword.merge(opts, credential_name: source.credential_name, proxy_url: proxy_url)
          )
        end

      with {:ok, current} <-
             enabled_source(Repo.one(from s in Source, where: s.id == ^id, lock: "FOR UPDATE")) do
        if current.updated_at == source.updated_at do
          # Commit failure diagnostics too, while returning the fetch error to the caller.
          {:ok, finish(current, now, result)}
        else
          {:error, :source_changed}
        end
      end
    end
  end

  defp enabled_source(nil), do: {:error, :not_found}
  defp enabled_source(%Source{enabled: false}), do: {:error, :source_disabled}
  defp enabled_source(source), do: {:ok, source}

  defp finish(source, now, {:ok, commit, entries}) do
    {releases, diagnostics} = import_entries(source, entries)
    status = if diagnostics == [], do: "synced", else: "partial"

    attrs = %{
      last_attempt_at: now,
      status: status,
      diagnostics: diagnostics,
      source_commit: commit
    }

    attrs = if diagnostics == [], do: Map.put(attrs, :last_success_at, now), else: attrs
    updated = source |> Source.changeset(attrs) |> Repo.update!()
    {:ok, %{source: updated, releases: releases, diagnostics: diagnostics}}
  end

  defp finish(source, now, {:error, reason}) do
    source
    |> Source.changeset(%{
      last_attempt_at: now,
      status: "failed",
      diagnostics: [diagnostic(nil, reason)]
    })
    |> Repo.update!()

    {:error, reason}
  end

  defp entries(source, files) do
    path = marketplace_path(source.path, files)

    with {:ok, bytes} <- Map.fetch(files, path),
         {:ok, %{"name" => name, "plugins" => plugins}}
         when is_binary(name) and name != "" and is_list(plugins) <- Formata.JSON.decode(bytes) do
      {:ok, plugins}
    else
      _ -> {:error, :invalid_marketplace}
    end
  end

  defp marketplace_path(path, files) when path in [nil, ""] do
    Enum.find(
      @marketplace_paths,
      ".agents/plugins/marketplace.json",
      &Map.has_key?(files, &1)
    )
  end

  defp marketplace_path(path, _files), do: path

  defp prepare_entries(source, catalog_commit, files, modes, entries, adapter, opts) do
    keys =
      for entry when is_map(entry) <- entries,
          key = entry["id"] || entry["name"],
          valid_identity?(key),
          do: key

    duplicate_keys = keys |> Enum.frequencies() |> Map.filter(fn {_key, count} -> count > 1 end)

    prepared =
      Enum.map(entries, fn entry ->
        with :ok <- validate_entry(entry, source.kind),
             false <- Map.has_key?(duplicate_keys, entry["id"] || entry["name"]),
             {:ok, commit, path, package, file_modes} <-
               package(entry, source, catalog_commit, files, modes, adapter, opts) do
          Plugins.prepare_import(package, %{
            publisher: source.name,
            file_modes: file_modes,
            identity: "source:" <> source.id <> "/" <> (entry["id"] || entry["name"] || path),
            source_id: source.id,
            source_commit: commit,
            source_path: path,
            provenance: %{
              "catalog_commit" => catalog_commit,
              "source_url" => source.url,
              "plugin_source_url" => plugin_url(entry, source)
            }
          })
        else
          true -> {:error, :ambiguous_marketplace_entry}
          error -> error
        end
      end)

    {:ok, catalog_commit, prepared}
  end

  defp import_entries(source, entries) do
    {releases, errors} =
      entries
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {entry, index}, {releases, errors} ->
        result =
          with {:ok, prepared} <- entry,
               {:ok, release} <- Plugins.import_prepared(prepared),
               do: maybe_publish(source, release)

        case result do
          {:ok, release} -> {[release | releases], errors}
          {:error, reason} -> {releases, [diagnostic("entry:#{index}", reason) | errors]}
        end
      end)

    {Enum.reverse(releases), Enum.reverse(errors)}
  end

  defp package(entry, source, commit, files, modes, adapter, opts) do
    case entry["source"] do
      %{"source" => "github", "repo" => repo} = remote when is_binary(repo) ->
        remote_package("https://github.com/" <> repo, remote, adapter, opts)

      %{"source" => kind, "url" => url} = remote when kind in ["git", "url", "git-subdir"] ->
        remote_package(url, remote, adapter, opts)

      %{"type" => "git", "url" => url} = remote ->
        remote_package(url, remote, adapter, opts)

      %{"source" => "local", "path" => path} ->
        maybe_fetch_local(commit, files, modes, path, opts)

      %{"type" => "local", "path" => path} ->
        maybe_fetch_local(commit, files, modes, path, opts)

      path when is_binary(path) ->
        maybe_fetch_local(commit, files, modes, path, opts)

      nil ->
        maybe_fetch_local(
          commit,
          files,
          modes,
          entry["path"] || source.path || "",
          opts
        )

      _ ->
        {:error, :unsupported_marketplace_source}
    end
  end

  defp maybe_fetch_local(commit, files, modes, path, opts) do
    with {:ok, path} <- normalize_path(path) do
      case Keyword.get(opts, :local_snapshots) do
        nil ->
          local_package(commit, files, modes, path)

        snapshots ->
          with {:ok, files, modes} <- Map.get(snapshots, path, {:error, :missing_plugin_path}),
               do: local_package(commit, files, modes, path)
      end
    end
  end

  defp validate_entry(entry, kind) when is_map(entry) do
    cond do
      kind == "marketplace" and is_nil(entry["source"]) ->
        {:error, :invalid_marketplace_source}

      Enum.any?(["id", "name"], fn key ->
        Map.has_key?(entry, key) and not valid_identity?(entry[key])
      end) ->
        {:error, :invalid_plugin_identity}

      true ->
        :ok
    end
  end

  defp validate_entry(_, _), do: {:error, :invalid_marketplace_entry}

  defp valid_identity?(value) when is_binary(value) do
    byte_size(value) in 1..255 and String.valid?(value) and
      not Regex.match?(~r/[[:cntrl:]]/, value) and
      not String.contains?(value, "\\") and
      not String.starts_with?(value, "/") and
      Enum.all?(String.split(value, "/"), &(&1 not in ["", ".", ".."]))
  end

  defp valid_identity?(_), do: false

  defp remote_package(url, remote, adapter, opts) when is_binary(url) do
    selectors = [remote["sha"], remote["ref"], remote["path"], remote["subdir"]]

    if Enum.all?(
         selectors,
         &(is_nil(&1) or (is_binary(&1) and String.valid?(&1) and not String.contains?(&1, <<0>>)))
       ) do
      with :ok <- Git.validate_url(url, opts),
           {:ok, path} <- normalize_path(remote["path"] || remote["subdir"] || ""),
           {:ok, commit, files, modes} <-
             fetch_snapshot(
               adapter,
               url,
               remote["sha"] || remote["ref"] || "HEAD",
               Keyword.put(opts, :path_prefix, path)
             ) do
        local_package(commit, files, modes, path)
      end
    else
      {:error, :invalid_marketplace_source}
    end
  end

  defp remote_package(_, _, _, _), do: {:error, :invalid_marketplace_source}

  defp local_package(commit, files, modes, path) do
    with {:ok, path} <- normalize_path(path) do
      prefix = if path == "", do: "", else: path <> "/"
      package = subtree(files, prefix)
      file_modes = subtree(modes, prefix)
      {:ok, commit, path, package, file_modes}
    end
  end

  defp normalize_path(path) when path in ["", ".", "./"], do: {:ok, ""}

  defp normalize_path(path) when is_binary(path) do
    normalized = path |> String.replace_prefix("./", "") |> String.trim_trailing("/")

    invalid =
      not String.valid?(path) or Path.type(path) == :absolute or
        String.contains?(path, ["\\", <<0>>]) or Regex.match?(~r/[[:cntrl:]]/, path) or
        Regex.match?(~r/\A[A-Za-z]:/, path) or
        Enum.any?(String.split(normalized, "/"), &(&1 in ["", ".", ".."]))

    if invalid, do: {:error, :unsafe_plugin_path}, else: {:ok, normalized}
  end

  defp normalize_path(_), do: {:error, :unsafe_plugin_path}

  defp subtree(files, prefix) do
    files
    |> Enum.filter(fn {file, _} -> String.starts_with?(file, prefix) end)
    |> Map.new(fn {file, bytes} -> {String.replace_prefix(file, prefix, ""), bytes} end)
  end

  defp fetch_snapshot(adapter, url, ref, opts) do
    Code.ensure_loaded!(adapter)

    if function_exported?(adapter, :snapshot_with_metadata, 3) do
      adapter.snapshot_with_metadata(url, ref, opts)
    else
      with {:ok, commit, files} <- adapter.snapshot(url, ref, opts), do: {:ok, commit, files, %{}}
    end
  end

  defp plugin_url(entry, source) do
    case entry["source"] do
      %{"source" => "github", "repo" => repo} when is_binary(repo) ->
        "https://github.com/" <> repo

      %{"source" => kind, "url" => url}
      when kind in ["git", "url", "git-subdir"] and is_binary(url) ->
        url

      %{"type" => "git", "url" => url} when is_binary(url) ->
        url

      _ ->
        source.url
    end
  end

  defp maybe_publish(%Source{auto_publish: true}, release),
    do: Plugins.publish_release(release.id)

  defp maybe_publish(_, release), do: {:ok, release}

  defp diagnostic(entry, reason),
    do: %{"entry" => entry, "code" => "sync_failed", "message" => safe_reason(reason)}

  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason({:git_failed, status}), do: "git_failed:#{status}"
  defp safe_reason(reason) when is_list(reason), do: "plugin_validation_failed"
  defp safe_reason(_), do: "sync_failed"
end
