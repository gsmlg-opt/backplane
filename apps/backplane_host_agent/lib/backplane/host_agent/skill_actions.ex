defmodule Backplane.HostAgent.SkillActions do
  @moduledoc "Connection-local operations on the skills in the last reported host inventory."

  use GenServer

  alias Backplane.HostAgent.Installer
  alias Backplane.SkillProtocol.{Bundle, PathSafety, TemporaryStorage}
  alias Phoenix.SocketClient.Channel

  @chunk_bytes 196_608
  @transfer_ttl_ms 120_000

  def start(channel, host_id \\ nil), do: GenServer.start(__MODULE__, {channel, host_id})

  def report(channel, entries) when is_pid(channel) and channel != self() do
    send(channel, {__MODULE__, :report, entries})
    :ok
  end

  def report(_channel, _entries), do: :ok

  @doc "Bind the preview to the paths and filesystem identities seen in this scan."
  def snapshot(inventory) do
    inventory = Map.delete(inventory, "reset_revision")
    entries = reported_entries(inventory)

    if complete?(inventory, entries) do
      revision =
        :crypto.hash(:sha256, :erlang.term_to_binary({inventory, entries}, [:deterministic]))
        |> Base.encode16(case: :lower)

      {Map.put(inventory, "reset_revision", revision), entries}
    else
      {inventory, entries}
    end
  end

  defp complete?(
         %{"directories" => dirs, "truncated" => false, "active_directories" => [_ | _] = active},
         entries
       ) do
    roots = Enum.map(dirs, & &1["path"])

    active -- roots == [] and
      Enum.all?(dirs, &(&1["status"] in ["available", "missing"])) and
      Enum.sum(Enum.map(dirs, &length(&1["skills"]))) == map_size(entries) and
      disjoint_roots?(roots, Map.values(entries))
  end

  defp complete?(_, _), do: false

  # Moving a parent skill must never move another scanned root along with it.
  defp disjoint_roots?(roots, entries) do
    roots = Enum.uniq(roots ++ Enum.map(entries, & &1.root))

    Enum.all?(entries, fn entry ->
      not Enum.any?(roots, &(&1 == entry.path or String.starts_with?(&1, entry.path <> "/")))
    end)
  end

  @doc "Stage the entire confirmed set before sync, including links to other skills."
  def reset(inventory, revision, sync) do
    case snapshot(inventory) do
      {%{"reset_revision" => ^revision}, entries} ->
        entries
        |> Map.values()
        |> Enum.uniq_by(& &1.path)
        |> Enum.sort_by(& &1.path)
        |> with_staged(sync)

      _ ->
        {:error, :inventory_changed}
    end
  end

  @impl true
  def init({channel, host_id}) do
    Process.monitor(channel)
    {:ok, %{channel: channel, host_id: host_id, entries: %{}, transfer: nil}}
  end

  @impl true
  def handle_cast({:report, entries}, state) do
    {:noreply, %{state | entries: entries}}
  end

  def handle_cast({:request, %{"call_id" => call_id} = request}, state) do
    if Process.alive?(state.channel) do
      {response, state} =
        case execute(request, state) do
          {:ok, result, next} -> {%{"ok" => true, "result" => result}, next}
          {:error, reason} -> {%{"ok" => false, "error" => Atom.to_string(reason)}, state}
        end

      Channel.push_async(
        state.channel,
        "skill_action_result",
        Map.put(response, "call_id", call_id)
      )

      {:noreply, state}
    else
      {:stop, :normal, state}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, channel, _reason}, %{channel: channel} = state),
    do: {:stop, :normal, state}

  # The requesting channel receives a bounded timeout if its result cannot be delivered.
  def handle_info(
        {:socket_client_push_error, channel, "skill_action_result", _reason},
        %{channel: channel} = state
      ) do
    {:noreply, %{state | transfer: nil}}
  end

  def handle_info({:timeout, timer, :expire_transfer}, %{transfer: %{timer: timer}} = state),
    do: {:noreply, %{state | transfer: nil}}

  def handle_info({:timeout, _, :expire_transfer}, state), do: {:noreply, state}

  @impl true
  def format_status(status) do
    Map.new(status, fn
      {key, _} when key in [:state, :message, :log] -> {key, :redacted}
      field -> field
    end)
  end

  defp execute(%{"operation" => "delete", "path" => root, "name" => name}, state) do
    with {:ok, entry} <- current_entry(state.entries, root, name),
         aliases = reported_aliases(state.entries, entry, name),
         {:ok, :deleted} <- with_staged([entry], fn -> {:ok, :deleted} end) do
      rows = for {path, basename} <- aliases, do: %{"path" => path, "name" => basename}
      {:ok, %{"removed" => rows}, %{state | entries: Map.drop(state.entries, aliases)}}
    end
  end

  defp execute(%{"operation" => "export"}, %{transfer: transfer}) when not is_nil(transfer),
    do: {:error, :transfer_busy}

  defp execute(%{"operation" => "export", "path" => root, "name" => name}, state) do
    with {:ok, entry} <- current_entry(state.entries, root, name),
         true <- exportable?(state.entries, entry),
         {:ok, bytes, files} <- pack(entry.target, state.channel),
         {:ok, ^entry} <- current_entry(state.entries, root, name) do
      id = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)

      transfer = %{
        id: id,
        bytes: bytes,
        files: files,
        entry: entry,
        root: root,
        name: name,
        timer: expiry_timer()
      }

      "sha256:" <> sha256 = Bundle.artifact_digest(bytes)
      result = %{"transfer_id" => id, "size" => byte_size(bytes), "sha256" => sha256}
      {:ok, result, %{state | transfer: transfer}}
    else
      false -> {:error, :unsafe_path}
      {:error, _} = error -> error
    end
  end

  defp execute(
         %{
           "operation" => "export_commit",
           "transfer_id" => id,
           "path" => root,
           "name" => name,
           "slug" => slug
         },
         %{transfer: %{id: id, root: root, name: name, entry: exported, files: files}} = state
       ) do
    with :ok <- authorize_adoption(exported, root, name, slug),
         {:ok, ^exported} <- current_entry(state.entries, root, name),
         {:ok, _bytes, current_files} <- pack(exported.target, state.channel),
         true <- current_files == files,
         {:ok, ^exported} <- current_entry(state.entries, root, name),
         :ok <- Installer.adopt(exported.path, state.host_id) do
      {:ok, %{"managed" => true}, state}
    else
      false -> {:error, :stale_skill}
      {:ok, _changed} -> {:error, :stale_skill}
      {:error, _} = error -> error
    end
  end

  defp execute(%{"operation" => "export_commit"}, _), do: {:error, :invalid_transfer}

  defp execute(
         %{"operation" => "export_chunk", "transfer_id" => id, "offset" => offset},
         %{transfer: %{id: id, bytes: bytes} = transfer} = state
       ) do
    if is_integer(offset) and offset >= 0 and offset < byte_size(bytes) do
      size = min(@chunk_bytes, byte_size(bytes) - offset)
      data = bytes |> binary_part(offset, size) |> Base.encode64()
      :erlang.cancel_timer(transfer.timer)

      {:ok, %{"offset" => offset, "data" => data},
       %{state | transfer: %{transfer | timer: expiry_timer()}}}
    else
      {:error, :invalid_offset}
    end
  end

  defp execute(
         %{"operation" => "export_close", "transfer_id" => id},
         %{transfer: %{id: id} = transfer} = state
       ) do
    :erlang.cancel_timer(transfer.timer)
    {:ok, %{}, %{state | transfer: nil}}
  end

  defp execute(%{"operation" => op}, _) when op in ["export_chunk", "export_close"],
    do: {:error, :invalid_transfer}

  defp execute(_, _), do: {:error, :invalid_request}

  defp expiry_timer, do: :erlang.start_timer(@transfer_ttl_ms, self(), :expire_transfer)

  defp reported_entries(inventory) do
    active =
      MapSet.new(inventory["active_directories"] || List.wrap(inventory["active_directory"]))

    for %{"path" => root, "status" => "available", "skills" => skills} <-
          inventory["directories"] || [],
        {:ok, base} <- [root_identity(root)],
        %{"name" => name} <- skills,
        safe_name?(name),
        {:ok, entry} <- [entry_identity(base, name)],
        into: %{},
        do: {{root, name}, Map.put(entry, :active, MapSet.member?(active, root))}
  end

  defp safe_name?(name) when is_binary(name) and byte_size(name) in 1..255 do
    String.valid?(name) and Path.basename(name) == name and not String.starts_with?(name, ".") and
      not String.contains?(name, ["/", "\0"])
  end

  defp safe_name?(_), do: false

  defp exportable?(entries, entry) do
    String.starts_with?(entry.target, entry.root <> "/") or
      Enum.any?(entries, fn {{root, name}, other} ->
        # Runtimes commonly link to a skill installed in another inventoried directory.
        other.path == entry.target and other.target == entry.target and
          current_entry(entries, root, name) == {:ok, other}
      end)
  end

  defp reported_aliases(entries, entry, name) do
    for {{root, ^name} = key, other} <- entries,
        Map.delete(other, :active) == Map.delete(entry, :active),
        root_identity(root) == {:ok, {entry.root, entry.root_id}},
        do: key
  end

  defp current_entry(entries, root, name) do
    with {:ok, entry} <- Map.fetch(entries, {root, name}),
         {:ok, base} <- root_identity(root),
         {:ok, current} <- entry_identity(base, name),
         true <- current == Map.delete(entry, :active) do
      {:ok, entry}
    else
      :error -> {:error, :not_reported}
      _ -> {:error, :stale_skill}
    end
  end

  defp adoptable?(entry, root) do
    is_binary(root) and entry.active and entry.path == entry.target and
      elem(entry.id, 0) == :directory and Path.dirname(entry.path) == entry.root
  end

  defp authorize_adoption(entry, root, name, slug) do
    if name == slug and adoptable?(entry, root), do: :ok, else: {:error, :unsafe_path}
  end

  defp root_identity(root) do
    with {:ok, real} <- PathSafety.realpath(root),
         {:ok, %{type: :directory} = stat} <- File.lstat(real),
         {:ok, actual} <- File.stat(root),
         true <- identity(stat) == identity(actual),
         do: {:ok, {real, identity(stat)}}
  end

  defp entry_identity({root, root_id}, name) do
    path = Path.join(root, name)

    with {:ok, stat} when stat.type in [:directory, :symlink] <- File.lstat(path),
         {:ok, target} <- PathSafety.realpath(path),
         {:ok, %{type: :directory} = target_stat} <- File.lstat(target),
         {:ok, actual} <- File.stat(path),
         true <- identity(target_stat) == identity(actual),
         {:ok, %{type: :regular} = doc} <- File.stat(Path.join(target, "SKILL.md"), time: :posix) do
      {:ok,
       %{
         root: root,
         root_id: root_id,
         path: path,
         id: identity(stat),
         target: target,
         target_id: identity(target_stat),
         document: {identity(doc), doc.size, doc.mtime, doc.ctime}
       }}
    else
      _ -> {:error, :stale_skill}
    end
  end

  defp identity(stat), do: {stat.type, stat.major_device, stat.minor_device, stat.inode}

  # Check the moved inode without following links. Their targets may already
  # have been staged. Nothing is discarded until all moves and sync succeed.
  defp with_staged(entries, run) do
    case Enum.reduce_while(entries, [], &stage/2) do
      {:error, _} = error ->
        error

      staged ->
        finish_staged(staged, run)
    end
  end

  defp stage(entry, staged) do
    with {:ok, root} <- File.lstat(entry.root),
         true <- identity(root) == entry.root_id,
         {:ok, dir} <- TemporaryStorage.directory(entry.root, ".backplane-skill-delete") do
      moved = Path.join(dir, Path.basename(entry.path))
      staged = [{entry, moved} | staged]

      with :ok <- File.rename(entry.path, moved),
           {:ok, stat} <- File.lstat(moved),
           true <- identity(stat) == entry.id do
        {:cont, staged}
      else
        _ -> abort_stage(staged)
      end
    else
      _ -> abort_stage(staged)
    end
  end

  defp abort_stage(staged) do
    {:halt, restore(staged, {:error, :delete_failed})}
  end

  defp finish_staged(staged, run) do
    case run.() do
      {:ok, %{"failed" => failed, "conflicts" => conflicts}} = result
      when failed > 0 or conflicts > 0 ->
        restore(staged, result)

      {:ok, _} = result ->
        removed = Enum.map(staged, &discard/1)
        if Enum.all?(removed, &(&1 == :ok)), do: result, else: {:error, :cleanup_failed}

      error ->
        restore(staged, error)
    end
  catch
    kind, reason ->
      restore(staged, :ok)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp discard({entry, moved}) do
    with {:ok, stat} <- File.lstat(moved),
         true <- identity(stat) == entry.id,
         {:ok, _} <- File.rm_rf(moved),
         do: File.rmdir(Path.dirname(moved))
  end

  defp restore(staged, result) do
    Enum.reduce(staged, result, fn {entry, moved}, outcome ->
      # If sync created a replacement, keep the original in its private stage.
      if match?({:error, :enoent}, File.lstat(entry.path)), do: File.rename(moved, entry.path)

      case File.rmdir(Path.dirname(moved)) do
        :ok -> outcome
        {:error, _} -> {:error, :recovery_needed}
      end
    end)
  end

  defp pack(path, channel) do
    with {:ok, stage} <- TemporaryStorage.directory(System.tmp_dir!(), "host-skill-export") do
      archive = Path.join(stage, "skill.tar.gz")

      try do
        with {:ok, bundle} <-
               Bundle.pack(path, archive,
                 validation_profile: :legacy,
                 validate_directory_name: false,
                 max_entries: 500,
                 exclude_root_files: [".backplane-host-agent"],
                 cancelled?: fn -> not Process.alive?(channel) end
               ),
             {:ok, bytes} <- File.read(archive) do
          {:ok, bytes, bundle.manifest.files}
        else
          _ -> {:error, :export_failed}
        end
      after
        File.rm_rf(stage)
      end
    else
      _ -> {:error, :export_failed}
    end
  end
end
