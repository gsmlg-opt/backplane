defmodule Backplane.HostAgent.SkillActions do
  @moduledoc "Connection-local operations on the skills in the last reported host inventory."

  use GenServer

  alias Backplane.SkillProtocol.{Bundle, PathSafety, TemporaryStorage}
  alias Phoenix.SocketClient.Channel

  @chunk_bytes 196_608
  @transfer_ttl_ms 120_000

  def start(channel), do: GenServer.start(__MODULE__, channel)

  def report(channel, inventory) when is_pid(channel) and channel != self() do
    send(channel, {__MODULE__, :report, inventory})
    :ok
  end

  def report(_channel, _inventory), do: :ok

  @impl true
  def init(channel) do
    Process.monitor(channel)
    {:ok, %{channel: channel, entries: %{}, transfer: nil}}
  end

  @impl true
  def handle_cast({:report, inventory}, state) do
    {:noreply, %{state | entries: reported_entries(inventory)}}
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
         :ok <- delete_entry(entry) do
      rows = for {path, basename} <- aliases, do: %{"path" => path, "name" => basename}
      {:ok, %{"removed" => rows}, %{state | entries: Map.drop(state.entries, aliases)}}
    end
  end

  defp execute(%{"operation" => "export"}, %{transfer: transfer}) when not is_nil(transfer),
    do: {:error, :transfer_busy}

  defp execute(%{"operation" => "export", "path" => root, "name" => name}, state) do
    with {:ok, entry} <- current_entry(state.entries, root, name),
         true <- exportable?(state.entries, entry),
         {:ok, bytes} <- pack(entry.target, state.channel),
         {:ok, ^entry} <- current_entry(state.entries, root, name) do
      id = :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
      transfer = %{id: id, bytes: bytes, timer: expiry_timer()}
      "sha256:" <> sha256 = Bundle.artifact_digest(bytes)
      result = %{"transfer_id" => id, "size" => byte_size(bytes), "sha256" => sha256}
      {:ok, result, %{state | transfer: transfer}}
    else
      false -> {:error, :unsafe_path}
      {:error, _} = error -> error
    end
  end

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
    for %{"path" => root, "status" => "available", "skills" => skills} <-
          inventory["directories"] || [],
        {:ok, base} <- [root_identity(root)],
        %{"name" => name} <- skills,
        safe_name?(name),
        {:ok, entry} <- [entry_identity(base, name)],
        into: %{},
        do: {{root, name}, entry}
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
    for {{root, ^name} = key, ^entry} <- entries,
        root_identity(root) == {:ok, {entry.root, entry.root_id}},
        do: key
  end

  defp current_entry(entries, root, name) do
    with {:ok, entry} <- Map.fetch(entries, {root, name}),
         {:ok, base} <- root_identity(root),
         {:ok, ^entry} <- entry_identity(base, name) do
      {:ok, entry}
    else
      :error -> {:error, :not_reported}
      _ -> {:error, :stale_skill}
    end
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
         {:ok, %{type: :regular}} <- File.stat(Path.join(target, "SKILL.md")) do
      {:ok,
       %{
         root: root,
         root_id: root_id,
         path: path,
         id: identity(stat),
         target: target,
         target_id: identity(target_stat)
       }}
    else
      _ -> {:error, :stale_skill}
    end
  end

  defp identity(stat), do: {stat.type, stat.major_device, stat.minor_device, stat.inode}

  # Move the entry out of the inventory before removing its tree. Recheck the
  # moved inode so a concurrent replacement at its old name is never erased.
  defp delete_entry(entry) do
    with {:ok, stage} <- TemporaryStorage.directory(entry.root, ".backplane-skill-delete") do
      moved = Path.join(stage, "skill")

      result =
        with :ok <- File.rename(entry.path, moved),
             {:ok, stat} <- File.lstat(moved),
             true <- identity(stat) == entry.id,
             {:ok, _} <- File.rm_rf(moved) do
          :ok
        else
          _ ->
            if match?({:error, :enoent}, File.lstat(entry.path)),
              do: File.rename(moved, entry.path)

            {:error, :delete_failed}
        end

      File.rmdir(stage)
      result
    else
      _ -> {:error, :delete_failed}
    end
  end

  defp pack(path, channel) do
    with {:ok, stage} <- TemporaryStorage.directory(System.tmp_dir!(), "host-skill-export") do
      archive = Path.join(stage, "skill.tar.gz")

      try do
        with {:ok, _} <-
               Bundle.pack(path, archive,
                 validation_profile: :legacy,
                 validate_directory_name: false,
                 max_entries: 500,
                 exclude_root_files: [".backplane-host-agent"],
                 cancelled?: fn -> not Process.alive?(channel) end
               ),
             {:ok, bytes} <- File.read(archive) do
          {:ok, bytes}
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
