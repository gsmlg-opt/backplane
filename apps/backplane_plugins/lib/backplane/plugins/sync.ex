defmodule Backplane.Plugins.Sync do
  @moduledoc """
  Claims a fenced run, prepares all packages outside any transaction and
  publishes successful entries atomically. Once accepted, a supervised run
  continues to completion even if its initiating request disconnects.
  """
  alias Backplane.{OutboundProxies, Plugins, Repo}
  alias Backplane.Plugins.{Git, SyncSupervisor}
  alias Backplane.Plugins.Sync.{Input, Run}

  @sync_timeout :timer.minutes(30)
  @repository_timeout :timer.minutes(5)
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
    with {:ok, id} <- Ecto.UUID.cast(source_id),
         {:ok, task} <- start(id, opts) do
      Task.await(task, :infinity)
    else
      :error -> {:error, :not_found}
      error -> error
    end
  end

  @doc false
  def start(id, opts) do
    repo = Repo.get_dynamic_repo()

    task =
      Task.Supervisor.async_nolink(SyncSupervisor, fn ->
        Repo.put_dynamic_repo(repo)
        trigger = Keyword.get(opts, :trigger, :manual)
        deadline = now_ms() + Keyword.get(opts, :wait_timeout, @sync_timeout)

        with {:ok, {run, source}} <- claim(id, trigger, deadline) do
          result = fetch(run, source, opts)
          commit(run, result)
        end
      end)

    {:ok, task}
  rescue
    error in RuntimeError ->
      case error.message do
        "reached the maximum number of tasks" <> _ -> {:error, :sync_busy}
        _ -> reraise error, __STACKTRACE__
      end
  end

  defp claim(id, trigger, deadline) do
    case Run.claim(id, trigger) do
      {:error, :sync_busy} when trigger == :manual ->
        remaining = deadline - now_ms()

        if remaining > 0 do
          Process.sleep(min(remaining, 150 + :rand.uniform(100)))
          claim(id, trigger, deadline)
        else
          {:error, :sync_busy}
        end

      result ->
        result
    end
  end

  defp fetch(run, source, opts) do
    timeout = Keyword.get(opts, :sync_timeout, @sync_timeout)
    repo = Repo.get_dynamic_repo()

    task =
      Task.async(fn ->
        Repo.put_dynamic_repo(repo)
        guarded(fn -> prepare(source, opts) end)
      end)

    await_fetch(run, task, now_ms() + timeout)
  end

  defp await_fetch(run, task, deadline) do
    remaining = max(0, deadline - now_ms())

    case Task.yield(task, min(remaining, Run.heartbeat_interval())) do
      {:ok, result} ->
        result

      nil ->
        with true <- now_ms() < deadline,
             {:ok, _} <- Run.renew(run) do
          await_fetch(run, task, deadline)
        else
          false -> cancel(task, :sync_timeout)
          {:error, reason} -> cancel(task, reason)
        end
    end
  end

  defp cancel(task, reason) do
    Task.shutdown(task, :brutal_kill)
    {:error, reason}
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # Never attach raw adapter exceptions, remote data or credential material to a
  # task crash log or a persisted diagnostic.
  defp guarded(fun) do
    fun.()
  catch
    _, _ -> {:error, :fetch_failed}
  end

  defp prepare(source, opts) do
    adapter =
      Keyword.get(opts, :adapter, Application.get_env(:backplane_plugins, :sync_adapter, Git))

    Code.ensure_loaded!(adapter)

    with {:ok, proxy} <- OutboundProxies.url(source),
         opts = Keyword.merge(opts, proxy_url: proxy, credential_name: source.credential_name),
         {:ok, catalog, entries} <- catalog(source, adapter, opts),
         true <- length(entries) <= Keyword.get(opts, :max_sync_entries, 2_000) do
      context = %{
        adapter: adapter,
        catalog: catalog,
        source: source,
        opts: Keyword.delete(opts, :credential_name),
        cached: Input.lookup(source.id),
        budget: :atomics.new(2, [])
      }

      prepare_entries(context, entries)
    else
      false -> {:error, :marketplace_too_large}
      error -> error
    end
  end

  defp catalog(%{kind: "plugin"} = source, _adapter, _opts) do
    {:ok, nil, [%{"path" => source.path || ""}]}
  end

  defp catalog(source, adapter, opts) do
    paths = if source.path in [nil, ""], do: @marketplace_paths, else: [source.path]
    index_opts = Keyword.merge(opts, paths: paths, max_total_bytes: 2_097_152)
    timeout = Keyword.get(opts, :repository_timeout, @repository_timeout)

    task =
      Task.async(fn ->
        guarded(fn -> fetch_snapshot(adapter, source.url, source.ref, index_opts) end)
      end)

    case Task.yield(task, timeout) do
      {:ok, {:ok, commit, files, _modes}} ->
        with {:ok, entries} <- entries(source, files), do: {:ok, commit, entries}

      {:ok, error} ->
        error

      nil ->
        cancel(task, :repository_timeout)
    end
  end

  defp prepare_entries(ctx, entries) do
    indexed = Enum.with_index(entries)
    targets = Enum.map(indexed, fn {entry, index} -> target(ctx, entry, index) end)
    {invalid, targets} = Enum.split_with(targets, &is_tuple/1)
    counts = Enum.frequencies_by(targets, & &1.identity)
    {duplicates, targets} = Enum.split_with(targets, &(counts[&1.identity] > 1))
    errors = invalid ++ Enum.map(duplicates, &{&1.index, {:error, :ambiguous_marketplace_entry}})

    groups =
      targets
      |> Enum.group_by(&{&1.url, &1.ref, &1.credential, &1.local})
      |> Map.values()
      |> Enum.sort_by(&hd(&1).index)

    groups
    |> Task.async_stream(fn group -> guarded(fn -> fetch_group(ctx, group) end) end,
      max_concurrency: Keyword.get(ctx.opts, :repository_concurrency, 4) |> max(1) |> min(8),
      timeout: Keyword.get(ctx.opts, :repository_timeout, @repository_timeout),
      on_timeout: :kill_task
    )
    |> Stream.zip(groups)
    |> Enum.reduce_while({ctx.catalog, errors}, &collect_group/2)
    |> case do
      {:error, _} = error -> error
      {commit, results} -> {:ok, commit, Enum.sort_by(results, &elem(&1, 0))}
    end
  end

  defp collect_group({{:ok, {:ok, commit, entries}}, _}, {catalog, acc}),
    do: {:cont, {catalog || commit, entries ++ acc}}

  defp collect_group({{:ok, {:error, :sync_too_large}}, _}, _),
    do: {:halt, {:error, :sync_too_large}}

  defp collect_group({result, group}, {catalog, acc}) do
    error =
      case result do
        {:ok, {:error, reason}} -> {:error, reason}
        {:exit, :timeout} -> {:error, :repository_timeout}
        _ -> {:error, :fetch_failed}
      end

    if catalog,
      do: {:cont, {catalog, Enum.map(group, &{&1.index, error}) ++ acc}},
      else: {:halt, error}
  end

  defp target(%{source: source, catalog: catalog}, entry, index) do
    with :ok <- validate_entry(entry, source.kind),
         {:ok, url, ref, path, local} <- origin(entry, source, catalog),
         {:ok, path} <- normalize_path(path) do
      key = entry["id"] || entry["name"] || path

      %{
        index: index,
        url: url,
        ref: ref,
        path: path,
        local: local,
        identity: "source:" <> source.id <> "/" <> key,
        credential:
          if(url == source.url,
            do: source.credential_name,
            else: source.repository_credentials[url]
          )
      }
    else
      error -> {index, error}
    end
  end

  defp origin(entry, source, catalog) do
    case entry["source"] do
      %{"source" => "github", "repo" => repo} = remote when is_binary(repo) ->
        remote("https://github.com/" <> repo, remote)

      %{"source" => kind, "url" => url} = remote when kind in ["git", "url", "git-subdir"] ->
        remote(url, remote)

      %{"type" => "git", "url" => url} = remote ->
        remote(url, remote)

      %{"source" => "local", "path" => path} ->
        {:ok, source.url, catalog, path, true}

      %{"type" => "local", "path" => path} ->
        {:ok, source.url, catalog, path, true}

      path when is_binary(path) ->
        {:ok, source.url, catalog, path, true}

      nil ->
        {:ok, source.url, source.ref, entry["path"], false}

      _ ->
        {:error, :unsupported_marketplace_source}
    end
  end

  defp remote(url, remote) when is_binary(url) do
    selectors = [remote["sha"], remote["ref"], remote["path"], remote["subdir"]]

    if Enum.all?(
         selectors,
         &(is_nil(&1) or (is_binary(&1) and String.valid?(&1) and not String.contains?(&1, <<0>>)))
       ) do
      {:ok, url, remote["sha"] || remote["ref"] || "HEAD",
       remote["path"] || remote["subdir"] || "", false}
    else
      {:error, :invalid_marketplace_source}
    end
  end

  defp remote(_, _), do: {:error, :invalid_marketplace_source}

  defp fetch_group(ctx, [first | _] = group) do
    opts = Keyword.put(ctx.opts, :credential_name, first.credential)

    with :ok <- Git.validate_url(first.url, opts),
         {:ok, commit, snapshots} <- snapshots(ctx, group, opts),
         true <- not first.local or commit == ctx.catalog do
      results = Enum.map(group, &{&1.index, prepare_entry(ctx, &1, commit, snapshots)})

      if Enum.any?(results, &match?({_, {:error, :sync_too_large}}, &1)),
        do: {:error, :sync_too_large},
        else: {:ok, commit, results}
    else
      false -> {:error, :catalog_commit_mismatch}
      error -> error
    end
  end

  defp snapshots(ctx, [first | _] = group, opts) do
    paths = Enum.uniq(Enum.map(group, & &1.path))
    # A local subtree is already pinned by the index. A remote branch, even on
    # an unchanged index, must be resolved to its current commit before reuse.
    paths = if first.local, do: missing_paths(ctx, group, ctx.catalog), else: paths

    cond do
      paths == [] ->
        {:ok, ctx.catalog, %{}}

      function_exported?(ctx.adapter, :snapshots_with_metadata, 4) ->
        opts = Keyword.put(opts, :paths_for_commit, &missing_paths(ctx, group, &1))
        ctx.adapter.snapshots_with_metadata(first.url, first.ref, paths, opts)

      true ->
        # Older adapters provide a single snapshot operation. Pin the first
        # successful commit for all subsequent reads within that repository.
        fallback_snapshots(ctx.adapter, first, paths, opts)
    end
  end

  defp fallback_snapshots(adapter, first, paths, opts) do
    paths
    |> Enum.reduce({nil, %{}}, fn path, {pinned, acc} ->
      result =
        fetch_snapshot(
          adapter,
          first.url,
          pinned || first.ref,
          Keyword.put(opts, :path_prefix, path)
        )

      case result do
        {:ok, commit, files, modes} when pinned == nil or pinned == commit ->
          {commit, Map.put(acc, path, {:ok, files, modes})}

        {:ok, _, _, _} ->
          {pinned, Map.put(acc, path, {:error, :catalog_commit_mismatch})}

        error ->
          {pinned, Map.put(acc, path, error)}
      end
    end)
    |> case do
      {nil, errors} -> Map.fetch!(errors, hd(paths))
      {commit, snapshots} -> {:ok, commit, snapshots}
    end
  end

  defp missing_paths(ctx, group, commit) do
    for entry <- group, not cached?(ctx, entry, commit), uniq: true, do: entry.path
  end

  defp cached?(ctx, entry, commit) do
    digest = Input.key(ctx.source, entry, commit)
    match?({^digest, _}, ctx.cached[entry.identity])
  end

  defp prepare_entry(ctx, entry, commit, snapshots) do
    digest = Input.key(ctx.source, entry, commit)

    case ctx.cached[entry.identity] do
      {^digest, id} ->
        {:cached, id}

      _ ->
        with {:ok, files, modes} <-
               Map.get(snapshots, entry.path, {:error, :missing_plugin_path}),
             {:ok, _, path, package, modes} <- local_package(commit, files, modes, entry.path),
             :ok <- charge(ctx, package),
             {:ok, prepared} <-
               Plugins.prepare_import(package, %{
                 publisher: ctx.source.name,
                 file_modes: modes,
                 identity: entry.identity,
                 source_id: ctx.source.id,
                 source_commit: commit,
                 source_path: path,
                 provenance: %{
                   "catalog_commit" => ctx.catalog || commit,
                   "source_url" => ctx.source.url,
                   "plugin_source_url" => entry.url
                 }
               }) do
          {:prepared, digest, prepared}
        end
    end
  end

  defp charge(ctx, package) do
    size =
      Enum.reduce(package, 0, fn {path, data}, n -> n + byte_size(path) + byte_size(data) end)

    if :atomics.add_get(ctx.budget, 1, size) <=
         Keyword.get(ctx.opts, :max_sync_bytes, 268_435_456) and
         :atomics.add_get(ctx.budget, 2, map_size(package)) <=
           Keyword.get(ctx.opts, :max_sync_files, 50_000),
       do: :ok,
       else: {:error, :sync_too_large}
  end

  defp commit(run, result) do
    Run.finish(run, &finish(&1, &2, result))
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError, Ecto.ConstraintError] ->
      Run.finish(run, &finish(&1, &2, {:error, :sync_database_error}))
  end

  defp finish(source, now, {:ok, commit, entries}) do
    {releases, diagnostics} =
      Enum.reduce(entries, {[], []}, fn {index, entry}, {releases, errors} ->
        case import_entry(source, entry) do
          {:ok, release} -> {[release | releases], errors}
          {:error, reason} -> {releases, [diagnostic("entry:#{index}", reason) | errors]}
        end
      end)

    diagnostics = Enum.reverse(diagnostics)
    attrs = %{last_attempt_at: now, diagnostics: diagnostics, source_commit: commit}

    attrs =
      if diagnostics == [] do
        Map.merge(attrs, %{
          status: "synced",
          last_success_at: now,
          failure_count: 0,
          next_retry_at: nil
        })
      else
        Map.merge(attrs, retry(source, now, "partial"))
      end

    updated = source |> Ecto.Changeset.change(attrs) |> Repo.update!()
    {:ok, %{source: updated, releases: Enum.reverse(releases), diagnostics: diagnostics}}
  end

  defp finish(source, now, {:error, reason}) do
    attrs =
      Map.merge(retry(source, now, "failed"), %{
        last_attempt_at: now,
        diagnostics: [diagnostic(nil, reason)]
      })

    source |> Ecto.Changeset.change(attrs) |> Repo.update!()
    {:error, reason}
  end

  defp retry(source, now, status) do
    failures = source.failure_count + 1
    seconds = min(source.interval_seconds * Integer.pow(2, min(failures - 1, 5)), 86_400)
    delay = max(source.interval_seconds, seconds) + :rand.uniform(60)
    %{status: status, failure_count: failures, next_retry_at: DateTime.add(now, delay)}
  end

  defp import_entry(_source, {:error, _} = error), do: error

  defp import_entry(source, entry) do
    Repo.query!("SAVEPOINT plugin_entry")

    try do
      release = persist(source, entry)
      release = if source.auto_publish, do: Plugins.publish_release!(release.id), else: release
      Repo.query!("RELEASE SAVEPOINT plugin_entry")
      {:ok, release}
    rescue
      error in Postgrex.Error ->
        case error.postgres do
          %{pg_code: <<code::binary-size(2), _::binary>>} when code in ["22", "23"] ->
            rollback_entry(:invalid_release)

          _ ->
            reraise error, __STACKTRACE__
        end

      Ecto.ConstraintError ->
        rollback_entry(:invalid_release)
    catch
      {:plugin_error, reason} -> rollback_entry(reason)
    end
  end

  defp rollback_entry(reason) do
    Repo.query!("ROLLBACK TO SAVEPOINT plugin_entry")
    Repo.query!("RELEASE SAVEPOINT plugin_entry")
    {:error, reason}
  end

  defp persist(source, {:prepared, digest, prepared}) do
    release = Plugins.import_prepared!(prepared)
    verify(release)
    Input.remember(source, prepared.plugin.identity, digest, release)
    release
  end

  defp persist(_source, {:cached, id}) do
    release = Plugins.get_release(id) || throw({:plugin_error, :not_found})
    verify(release)
    release
  end

  defp verify(release) do
    case Plugins.verify_artifact(release.artifact, release.artifact_digest) do
      {:ok, _} -> :ok
      {:error, reason} -> throw({:plugin_error, reason})
    end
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

  defp diagnostic(entry, reason),
    do: %{"entry" => entry, "code" => "sync_failed", "message" => safe_reason(reason)}

  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason({:git_failed, status}), do: "git_failed:#{status}"
  defp safe_reason(reason) when is_list(reason), do: "plugin_validation_failed"
  defp safe_reason(_), do: "sync_failed"
end
