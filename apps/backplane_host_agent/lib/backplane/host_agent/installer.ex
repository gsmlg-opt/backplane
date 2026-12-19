defmodule Backplane.HostAgent.Installer do
  @moduledoc """
  Installs validated extracted skills into configured local target roots.
  """

  alias Backplane.HostAgent.{Channel, Checksum, HTTPBody, LocalStore, SkillBundle}

  @slug_format ~r/\A[a-z0-9][a-z0-9-]*\z/
  @bundle_chunk_size 49_152
  @bundle_byte_limit 128 * 1024 * 1024
  @bundle_chunk_limit 8192
  @bundle_timeout :timer.minutes(3)
  @download_idle_timeout 15_000
  @owner_file ".backplane-host-agent"

  def install(skill, config) do
    slug = field(skill, :slug)

    with :ok <- validate_slug(slug),
         {:ok, paths} <- work_paths(config, slug) do
      owner = self()
      cleanup = spawn(fn -> watch_install(owner, paths.work_root) end)

      try do
        with {:ok, [_ | _] = target_plan} <-
               resolve_install_targets(skill, field(config, :targets, []), true),
             :ok <- ensure_replaceable(target_plan, slug, field(config, :host_id)),
             :ok <- File.mkdir_p(paths.work_root),
             {:ok, archive_path} <- download_archive(skill, config, paths.archive_path),
             :ok <-
               Checksum.verify_file(archive_path, normalized_checksum(field(skill, :checksum))),
             {:ok, bundle_root} <- extract_archive(archive_path, paths.extract_root),
             {:ok, _root} <- SkillBundle.validate(bundle_root),
             {:ok, installed} <-
               install_targets(bundle_root, slug, target_plan, field(config, :host_id)) do
          {:ok, installed}
        else
          {:ok, []} -> {:ok, []}
          {:error, reason} -> {:error, reason}
          {:error, reason, _file} -> {:error, reason}
        end
      after
        remove_if_exists(paths.work_root)
        send(cleanup, :done)
      end
    end
  end

  # An untrappable exit skips the installer’s after block. Remove only this
  # attempt's randomly named work directory, never another installer's files.
  defp watch_install(owner, path) do
    ref = Process.monitor(owner)

    receive do
      :done -> :ok
      {:DOWN, ^ref, :process, ^owner, _} -> remove_if_exists(path)
    end
  end

  def remove(skill, config) do
    slug = field(skill, :slug)

    with :ok <- validate_slug(slug),
         {:ok, target_plan} <- resolve_remove_targets(skill, config),
         :ok <- remove_targets(slug, target_plan, field(config, :host_id)) do
      {:ok, field(skill, :targets, [])}
    end
  end

  def install_extracted(source_root, skill, targets) do
    slug = skill["slug"]

    with :ok <- validate_slug(slug),
         {:ok, _root} <- SkillBundle.validate(source_root),
         {:ok, target_plan} <- resolve_install_targets(skill, targets) do
      install_targets(source_root, slug, target_plan, nil)
    end
  end

  def repair_needed?(skill, config) do
    slug = field(skill, :slug)

    with :ok <- validate_slug(slug),
         {:ok, targets} <- resolve_install_targets(skill, field(config, :targets, [])) do
      Enum.any?(targets, fn {_name, root} ->
        path = Path.join(root, slug)

        not File.regular?(Path.join(path, "SKILL.md")) or
          (field(config, :skill_directory_override) == true and
             not managed?(path, field(config, :host_id)))
      end)
    else
      _ -> true
    end
  end

  defp resolve_install_targets(skill, targets, create_missing? \\ false) do
    paths = LocalStore.paths_by_name(targets)

    plan =
      for name <- field(skill, :targets, []),
          root <- Map.get(paths, name, [nil]),
          do: {name, root}

    case Enum.find(plan, fn {_name, root} -> not installable_root?(root, create_missing?) end) do
      nil -> {:ok, plan}
      {name, _root} -> {:error, {:target_missing, name}}
    end
  end

  defp resolve_remove_targets(skill, config) do
    configured = LocalStore.paths_by_name(field(config, :targets, []), false)
    recorded = field(skill, :target_paths, %{})
    override? = field(config, :skill_directory_override) == true

    plan =
      for name <- field(skill, :targets, []),
          roots = Map.get(configured, name, [nil]),
          root <- List.wrap(Map.get(recorded, name, roots)),
          # Retired deployment directories are left on disk, even when a skill is deselected.
          not (override? and name == "agents") or root in roots,
          do: {name, root}

    case Enum.find(plan, fn {_name, root} -> not is_binary(root) end) do
      nil -> {:ok, plan}
      {name, _root} -> {:error, {:target_missing, name}}
    end
  end

  defp remove_targets(slug, target_plan, owner) do
    Enum.reduce_while(target_plan, :ok, fn {_name, target_root}, :ok ->
      case remove_one(target_root, slug, owner) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp remove_one(target_root, slug, owner) do
    target_root = Path.expand(target_root)
    path = Path.expand(Path.join(target_root, slug))

    with :ok <- validate_contained_path(target_root, path, slug) do
      if is_nil(owner) or owned?(path, owner), do: remove_if_exists(path), else: :ok
    end
  end

  defp install_targets(source_root, slug, target_plan, owner) do
    Enum.reduce_while(target_plan, {:ok, []}, fn {target_name, target_root}, {:ok, installed} ->
      case replace_install(source_root, target_root, slug, owner) do
        :ok -> {:cont, {:ok, [target_name | installed]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, installed} -> {:ok, installed |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp ensure_replaceable(targets, slug, owner) do
    Enum.reduce_while(targets, :ok, fn {_target_name, target_root}, :ok ->
      case replaceable?(Path.join(target_root, slug), owner) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp replaceable?(_path, nil), do: :ok

  defp replaceable?(path, owner) do
    case File.lstat(path) do
      {:error, :enoent} ->
        :ok

      {:ok, %{type: :directory}} ->
        if owned?(path, owner), do: :ok, else: {:error, {:local_skill_conflict, path}}

      {:ok, _} ->
        {:error, {:local_skill_conflict, path}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Check the ownership marker in a skill installed by this host agent."
  def managed?(path, owner) when is_binary(owner), do: owned?(path, owner)
  def managed?(_path, _owner), do: false

  @doc "Mark an uploaded real skill directory as managed without replacing existing markers."
  def adopt(path, owner) when is_binary(owner) and byte_size(owner) > 0 do
    with {:ok, %{type: :directory}} <- File.lstat(path),
         {:ok, ^path} <- Backplane.SkillProtocol.PathSafety.realpath(path) do
      case File.open(Path.join(path, @owner_file), [:write, :binary, :exclusive]) do
        {:ok, file} ->
          try do
            case IO.binwrite(file, owner) do
              :ok -> :ok
              _ -> {:error, :unsafe_path}
            end
          after
            File.close(file)
          end

        {:error, :eexist} ->
          if owned?(path, owner), do: :ok, else: {:error, :unsafe_path}

        _ ->
          {:error, :unsafe_path}
      end
    else
      _ -> {:error, :unsafe_path}
    end
  end

  def adopt(_path, _owner), do: {:error, :unsafe_path}

  defp owned?(path, owner) do
    marker = Path.join(path, @owner_file)

    with {:ok, %{type: :directory}} <- File.lstat(path),
         {:ok, %{type: :regular, size: size}} when size == byte_size(owner) <- File.lstat(marker) do
      File.read(marker) == {:ok, owner}
    else
      _ -> false
    end
  end

  defp installable_root?(root, create_missing?) when is_binary(root) do
    case File.stat(root) do
      {:ok, %{type: :directory}} -> true
      {:error, :enoent} -> create_missing?
      _ -> false
    end
  end

  defp installable_root?(_root, _create_missing?), do: false

  defp validate_slug(slug) when is_binary(slug) do
    if Regex.match?(@slug_format, slug) do
      :ok
    else
      {:error, {:invalid_slug, slug}}
    end
  end

  defp validate_slug(slug), do: {:error, {:invalid_slug, slug}}

  defp work_paths(config, slug) do
    case field(config, :work_dir) do
      work_dir when is_binary(work_dir) ->
        work_dir = Path.expand(work_dir)
        work_root = Path.expand(Path.join(work_dir, "#{slug}-#{unique_suffix()}"))

        with :ok <- validate_contained_path(work_dir, work_root, slug) do
          {:ok,
           %{
             archive_path: Path.join(work_root, "archive.tar.gz"),
             extract_root: Path.join(work_root, "extract"),
             work_root: work_root
           }}
        end

      _work_dir ->
        {:error, :missing_work_dir}
    end
  end

  defp download_archive(skill, config, archive_path) do
    with :ok <- File.mkdir_p(Path.dirname(archive_path)),
         :ok <- fetch_archive(skill, config, archive_path) do
      {:ok, archive_path}
    end
  rescue
    error in File.Error -> {:error, {:file_error, error.reason}}
  end

  defp fetch_archive(skill, config, archive_path) do
    case field(skill, :bundle) do
      bundle when is_map(bundle) -> fetch_bundle_archive(skill, bundle, config, archive_path)
      _bundle -> fetch_http_archive(skill, config, archive_path)
    end
  end

  defp fetch_http_archive(skill, config, archive_path) do
    with {:ok, url} <- download_url(skill, config) do
      headers = download_headers(config)

      case field(config, :download_fun) do
        fun when is_function(fun, 3) ->
          case fun.(url, headers, archive_path) do
            :ok -> {:ok, archive_path}
            {:ok, _value} -> {:ok, archive_path}
            {:error, _reason} = error -> error
            other -> {:error, {:download_failed, other}}
          end

        _fun ->
          case http_download(url, headers, archive_path, field(config, :http_options, [])) do
            {:ok, status} when status in 200..299 -> {:ok, archive_path}
            {:ok, status} -> {:error, {:download_failed, status}}
            {:error, reason} -> {:error, {:download_failed, reason}}
          end
      end
    end
    |> case do
      {:ok, ^archive_path} -> :ok
      other -> other
    end
  end

  # Streams the response body into the archive file, whatever the status, then
  # reports the status. Reads idle out after 15 s without data.
  defp http_download(url, headers, archive_path, http_options) do
    fetch_options =
      Keyword.merge(
        [
          method: "GET",
          headers: headers,
          stream_response: true,
          timeout: :infinity,
          read_idle_timeout: @download_idle_timeout,
          response_stream_idle_timeout: @download_idle_timeout
        ],
        http_options
      )

    case url |> HTTP.fetch(fetch_options) |> HTTP.Promise.await(:infinity) do
      %HTTP.Response{status: status} = response ->
        write_body(response, archive_path, status)

      {:error, reason} ->
        {:error, reason}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  defp write_body(response, archive_path, status) do
    {file, collect} = Collectable.into(File.stream!(archive_path))
    write = fn chunk, file -> {:cont, collect.(file, {:cont, chunk})} end

    case HTTPBody.reduce(response, :infinity, file, write) do
      {:ok, file} ->
        collect.(file, :done)
        {:ok, status}

      {:error, reason, file} ->
        collect.(file, :halt)
        {:error, reason}
    end
  end

  defp fetch_bundle_archive(skill, bundle, config, archive_path) do
    protocol = field(config, :skill_bundle_protocol, "skill_bundle.v1")
    size = field(config, :bundle_chunk_size, @bundle_chunk_size)

    timeout = budget(config, :bundle_timeout_ms, @bundle_timeout)
    limit = budget(config, :bundle_byte_limit, @bundle_byte_limit)

    task =
      Task.async(fn ->
        download_bundle(skill, bundle, config, archive_path, protocol, size, limit)
      end)

    case Task.yield(task, timeout) do
      {:ok, result} ->
        result

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :bundle_timeout}
    end
  end

  defp budget(config, key, max) do
    case field(config, key) do
      n when is_integer(n) and n > 0 -> min(n, max)
      _ -> max
    end
  end

  defp download_bundle(skill, bundle, config, archive_path, protocol, size, limit) do
    with :ok <- validate_bundle_request(protocol, size),
         {:ok, first} <- request_bundle_chunk(skill, bundle, config, 0, size),
         {:ok, count} <- chunk_count(first),
         :ok <- within_budget(count, @bundle_chunk_limit) do
      transfer = %{
        protocol: protocol,
        count: count,
        limit: limit,
        size: size,
        checksum: field(skill, :checksum)
      }

      download = fn index -> request_bundle_chunk(skill, bundle, config, index, size) end

      case File.open(
             archive_path,
             [:binary, :write],
             &write_chunks(&1, first, transfer, download)
           ) do
        {:ok, result} -> result
        {:error, _reason} = error -> error
      end
    end
  end

  defp write_chunks(file, first, transfer, download) do
    Enum.reduce_while(0..(transfer.count - 1), 0, fn index, written ->
      next = if index == 0, do: {:ok, first}, else: download.(index)

      with {:ok, chunk} <- next,
           {:ok, data} <- decode_chunk(chunk, index, transfer),
           total = written + byte_size(data),
           :ok <- within_budget(total, transfer.limit),
           :ok <- IO.binwrite(file, data) do
        {:cont, total}
      else
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      n when is_integer(n) -> :ok
      error -> error
    end
  end

  defp within_budget(value, limit) when value <= limit, do: :ok
  defp within_budget(_, _), do: {:error, :bundle_too_large}

  defp validate_bundle_request("skill_bundle.v1", size) when is_integer(size) and size > 0,
    do: :ok

  defp validate_bundle_request("skill_bundle.v2", size) when size in 1..@bundle_chunk_size,
    do: :ok

  defp validate_bundle_request(_, _), do: {:error, :invalid_bundle_chunk}

  defp request_bundle_chunk(skill, bundle, config, chunk_index, chunk_size) do
    case field(config, :bundle_fun) do
      fun when is_function(fun, 4) ->
        fun.(skill, bundle, chunk_index, chunk_size) |> normalize_bundle_reply()

      _fun ->
        push_bundle_request(skill, bundle, config, chunk_index, chunk_size)
    end
  end

  defp push_bundle_request(skill, bundle, config, chunk_index, chunk_size) do
    with event when is_binary(event) <- field(bundle, :event),
         channel when is_pid(channel) <- field(config, :channel) do
      channel_module = field(config, :channel_module, Channel)

      payload = %{
        "id" => field(skill, :id),
        "slug" => field(skill, :slug),
        "checksum" => field(skill, :checksum),
        "chunk_index" => chunk_index,
        "chunk_size" => chunk_size
      }

      safe_channel_push(channel_module, channel, event, payload)
    else
      _missing -> {:error, :missing_bundle_channel}
    end
  end

  defp safe_channel_push(channel_module, channel, event, payload) do
    channel_module.push(channel, event, payload) |> normalize_bundle_reply()
  catch
    :exit, reason -> {:error, {:channel_exit, reason}}
  end

  defp normalize_bundle_reply({:ok, %{"ok" => true, "result" => chunk}}) when is_map(chunk),
    do: {:ok, chunk}

  defp normalize_bundle_reply({:ok, %{ok: true, result: chunk}}) when is_map(chunk),
    do: {:ok, chunk}

  defp normalize_bundle_reply({:ok, %{"ok" => false, "error" => reason}}), do: {:error, reason}
  defp normalize_bundle_reply({:ok, %{ok: false, error: reason}}), do: {:error, reason}
  defp normalize_bundle_reply({:ok, chunk}) when is_map(chunk), do: {:ok, chunk}
  defp normalize_bundle_reply({:error, reason}), do: {:error, reason}
  defp normalize_bundle_reply(_other), do: {:error, :invalid_bundle_chunk}

  defp chunk_count(chunk) do
    case field(chunk, :chunk_count) do
      count when is_integer(count) and count > 0 -> {:ok, count}
      _count -> {:error, :invalid_bundle_chunk}
    end
  end

  defp decode_chunk(chunk, index, %{
         protocol: "skill_bundle.v2",
         count: count,
         size: size,
         checksum: checksum
       }) do
    with "skill_bundle.v2" <- field(chunk, :protocol),
         "binary" <- field(chunk, :encoding),
         ^index <- field(chunk, :chunk_index),
         ^count <- field(chunk, :chunk_count),
         ^size <- field(chunk, :chunk_size),
         ^checksum when is_binary(checksum) <- field(chunk, :checksum),
         data when is_binary(data) <- field(chunk, :data),
         true <- valid_chunk_size?(byte_size(data), index, count, size) do
      {:ok, data}
    else
      _ -> {:error, :invalid_bundle_chunk}
    end
  end

  defp decode_chunk(chunk, expected_index, %{
         protocol: "skill_bundle.v1",
         count: count,
         checksum: checksum
       }) do
    with ^expected_index <- field(chunk, :chunk_index),
         ^count <- field(chunk, :chunk_count),
         ^checksum <- field(chunk, :checksum, checksum),
         "base64" <- field(chunk, :encoding),
         data when is_binary(data) <- field(chunk, :data),
         {:ok, decoded} <- Base.decode64(data) do
      {:ok, decoded}
    else
      :error -> {:error, :invalid_bundle_chunk}
      _value -> {:error, :invalid_bundle_chunk}
    end
  end

  defp valid_chunk_size?(bytes, index, count, size) do
    if index == count - 1,
      do: bytes <= size and (bytes > 0 or count == 1),
      else: bytes == size
  end

  defp download_url(skill, config) do
    case field(skill, :download_url) do
      url when is_binary(url) ->
        uri = URI.parse(url)

        if uri.scheme do
          {:ok, url}
        else
          with hub_url when is_binary(hub_url) <- field(config, :hub_url) do
            {:ok, String.trim_trailing(hub_url, "/") <> "/" <> String.trim_leading(url, "/")}
          else
            _hub_url -> {:error, :missing_hub_url}
          end
        end

      _url ->
        {:error, :missing_download_url}
    end
  end

  defp download_headers(config) do
    case field(config, :token) do
      token when is_binary(token) -> [{"X-Backplane-Host-Token", token}]
      _token -> []
    end
  end

  defp normalized_checksum(nil), do: nil
  defp normalized_checksum("sha256:" <> _rest = checksum), do: checksum
  defp normalized_checksum(checksum) when is_binary(checksum), do: "sha256:" <> checksum
  defp normalized_checksum(checksum), do: checksum

  defp extract_archive(archive_path, extract_root) do
    with {:ok, root} <- archive_root(archive_path),
         :ok <- File.mkdir_p(extract_root),
         :ok <- extract_tar(archive_path, extract_root) do
      {:ok, Path.join(extract_root, root)}
    end
  end

  defp archive_root(archive_path) do
    with {:ok, entries} <- tar_entries(archive_path),
         {:ok, root} <- skill_root(entries),
         :ok <- validate_single_root(entries, root) do
      {:ok, root}
    end
  end

  defp tar_entries(archive_path) do
    case :erl_tar.table(String.to_charlist(archive_path), [:compressed, :verbose]) do
      {:ok, entries} ->
        normalize_tar_entries(entries)

      {:error, _reason} = error ->
        error
    end
  end

  defp normalize_tar_entries(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      with {:ok, name, type} <- normalize_tar_entry(entry),
           :ok <- validate_tar_path(name),
           :ok <- validate_tar_type(name, type) do
        {:cont, {:ok, [%{name: name, type: type} | acc]}}
      else
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      {:error, _reason} = error -> error
    end
  end

  defp normalize_tar_entry({name, type, _size, _mtime, _mode, _uid, _gid}) do
    {:ok, IO.chardata_to_string(name), type}
  end

  defp normalize_tar_entry({name, _size, type}) do
    {:ok, IO.chardata_to_string(name), type}
  end

  defp normalize_tar_entry(_entry), do: {:error, :malformed_tar_entry}

  defp validate_tar_path(name) do
    cond do
      name == "" -> {:error, {:unsafe_path, name}}
      Path.type(name) == :absolute -> {:error, {:unsafe_path, name}}
      String.contains?(name, "\\") -> {:error, {:unsafe_path, name}}
      ".." in path_segments(name) -> {:error, {:unsafe_path, name}}
      windows_drive_path?(name) -> {:error, {:unsafe_path, name}}
      percent_encoded_dot_path?(name) -> {:error, {:unsafe_path, name}}
      true -> :ok
    end
  end

  defp validate_tar_type(_name, :regular), do: :ok
  defp validate_tar_type(_name, :directory), do: :ok
  defp validate_tar_type(name, type), do: {:error, {:unsupported_entry_type, name, type}}

  defp skill_root(entries) do
    file_entries = Enum.filter(entries, &(&1.type == :regular))

    case Enum.filter(file_entries, fn entry ->
           Path.basename(entry.name) == "SKILL.md" and length(Path.split(entry.name)) <= 2
         end) do
      [%{name: skill_path}] ->
        root = Path.dirname(skill_path)

        if root in [".", ""] do
          {:error, :missing_skill_root}
        else
          {:ok, root}
        end

      [] ->
        {:error, :missing_skill_md}

      _multiple ->
        {:error, :ambiguous_skill_md}
    end
  end

  defp validate_single_root(entries, root) do
    if Enum.all?(entries, &under_root?(&1.name, root)) do
      :ok
    else
      {:error, :ambiguous_archive}
    end
  end

  defp under_root?(name, root), do: name == root or String.starts_with?(name, root <> "/")

  defp extract_tar(archive_path, extract_root) do
    case :erl_tar.extract(String.to_charlist(archive_path), [
           :compressed,
           {:cwd, String.to_charlist(extract_root)}
         ]) do
      :ok -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp windows_drive_path?(name),
    do: Enum.any?(path_segments(name), &Regex.match?(~r/^[A-Za-z]:/, &1))

  defp percent_encoded_dot_path?(name),
    do: Enum.any?(path_segments(name), &Regex.match?(~r/%2e/i, &1))

  defp path_segments(name), do: String.split(name, "/", trim: false)

  defp replace_install(source_root, target_root, slug, owner) do
    with {:ok, paths} <- install_paths(target_root, slug) do
      stage_install(source_root, paths, owner)
    end
  end

  defp stage_install(source_root, paths, owner) do
    with :ok <- replaceable?(paths.final_path, owner),
         :ok <- File.mkdir_p(paths.tmp_root),
         {:ok, %{type: :directory}} <- File.lstat(paths.tmp_root),
         {:ok, _copied} <- File.cp_r(source_root, paths.tmp_path),
         :ok <- write_owner(paths.tmp_path, owner),
         :ok <- remove_if_exists(paths.backup_path),
         :ok <- replaceable?(paths.final_path, owner),
         :ok <- move_existing(paths.final_path, paths.backup_path),
         :ok <- rename_with_restore(paths.tmp_path, paths.final_path, paths.backup_path),
         :ok <- remove_if_exists(paths.backup_path) do
      :ok
    else
      {:ok, _invalid_tmp_root} ->
        {:error, :unsafe_skill_temp_directory}

      {:error, reason, _file} ->
        remove_if_exists(paths.tmp_path)
        {:error, reason}

      {:error, {:restore_failed, _reason} = reason} ->
        {:error, reason}

      {:error, reason} ->
        with {:ok, %{type: :directory}} <- File.lstat(paths.tmp_root),
             do: remove_if_exists(paths.tmp_path)

        {:error, reason}
    end
  end

  defp write_owner(_path, nil), do: :ok
  defp write_owner(path, owner), do: File.write(Path.join(path, @owner_file), owner)

  defp install_paths(target_root, slug) do
    target_root = Path.expand(target_root)
    tmp_root = Path.join(target_root, ".backplane-tmp")
    tmp_path = Path.expand(Path.join(tmp_root, "#{slug}-#{unique_suffix()}"))
    final_path = Path.expand(Path.join(target_root, slug))
    backup_path = Path.expand(Path.join(tmp_root, "#{slug}-#{unique_suffix()}.backup"))

    with :ok <- validate_contained_path(target_root, tmp_path, slug),
         :ok <- validate_contained_path(target_root, final_path, slug),
         :ok <- validate_contained_path(target_root, backup_path, slug) do
      {:ok,
       %{
         backup_path: backup_path,
         final_path: final_path,
         tmp_path: tmp_path,
         tmp_root: tmp_root
       }}
    end
  end

  defp validate_contained_path(target_root, path, slug) do
    if path == target_root or String.starts_with?(path, target_root <> "/") do
      :ok
    else
      {:error, {:invalid_slug, slug}}
    end
  end

  defp move_existing(final_path, backup_path) do
    if File.exists?(final_path) do
      File.rename(final_path, backup_path)
    else
      :ok
    end
  end

  defp rename_with_restore(tmp_path, final_path, backup_path) do
    case File.rename(tmp_path, final_path) do
      :ok ->
        :ok

      {:error, reason} ->
        case restore_backup(final_path, backup_path) do
          :ok -> {:error, reason}
          {:error, {:restore_failed, _reason}} = error -> error
        end
    end
  end

  defp restore_backup(final_path, backup_path) do
    if File.exists?(backup_path) and not File.exists?(final_path) do
      case File.rename(backup_path, final_path) do
        :ok -> :ok
        {:error, reason} -> {:error, {:restore_failed, reason}}
      end
    else
      :ok
    end
  end

  defp remove_if_exists(path) do
    if File.exists?(path) do
      case File.rm_rf(path) do
        {:ok, _removed} -> :ok
        {:error, _path, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp unique_suffix do
    8
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  defp field(map, key, default \\ nil) do
    Map.get(map, key, Map.get(map, Atom.to_string(key), default))
  end
end
