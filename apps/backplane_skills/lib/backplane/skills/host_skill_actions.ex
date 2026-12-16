defmodule Backplane.Skills.HostSkillActions do
  @moduledoc "Delete installed host skills or import their bundles into Skills Upload."

  alias Backplane.SkillProtocol.TemporaryStorage
  alias Backplane.Skills
  alias Backplane.Skills.{AgentManage, HostSkillSelection}

  @chunk_bytes 192 * 1024
  @max_archive_bytes 16 * 1024 * 1024

  @doc "Refresh all scanned roots and return the exact entries to confirm before a reset."
  def prepare_reset(host_id) do
    with {:ok, previous} <- AgentManage.get_agent(host_id),
         {:ok, _} <- request(host_id, "refresh", %{}),
         {:ok, current} <- AgentManage.get_agent(host_id) do
      cond do
        not current.skill_actions_supported ->
          {:error, :unsupported}

        not current.skill_inventory_current or current.pid != previous.pid or
            current.skill_inventory_reported_at == previous.skill_inventory_reported_at ->
          {:error, :incomplete_inventory}

        HostSkillSelection.settings(current.host)["directories"] == [] ->
          {:error, :no_deployment_directory}

        true ->
          reset_entries(current.skill_inventory)
      end
    end
  end

  defp reset_entries(
         %{
           "truncated" => false,
           "directories" => dirs,
           "active_directories" => active
         } = inventory
       ) do
    cond do
      active == [] ->
        {:error, :no_deployment_directory}

      Enum.any?(dirs, &(&1["status"] == "unavailable")) or
          active -- Enum.map(dirs, & &1["path"]) != [] ->
        {:error, :incomplete_inventory}

      not is_binary(inventory["reset_revision"]) ->
        {:error, :unsupported}

      true ->
        entries =
          for dir <- dirs,
              skill <- dir["skills"],
              do: %{"path" => dir["path"], "name" => skill["name"]}

        {:ok,
         %{
           entries: Enum.sort_by(entries, &{&1["path"], &1["name"]}),
           revision: inventory["reset_revision"]
         }}
    end
  end

  defp reset_entries(_inventory), do: {:error, :incomplete_inventory}

  @doc "Recheck the preview and let the host stage and sync the confirmed set in one operation."
  def reset(host_id, confirmed) do
    # Closing the admin page must not cancel an initialization already confirmed.
    Backplane.Skills.HostResetSupervisor
    |> Task.Supervisor.async_nolink(fn -> reset_and_sync(host_id, confirmed) end)
    |> Task.await(:infinity)
  end

  defp reset_and_sync(host_id, confirmed) do
    case prepare_reset(host_id) do
      {:ok, ^confirmed} -> request(host_id, "reset", %{"revision" => confirmed.revision})
      {:ok, _} -> {:error, :inventory_changed}
      {:error, _} = error -> error
    end
  end

  def run(host_id, action, entries) when action in [:delete, :upload] and is_list(entries) do
    {results, _removed} =
      entries
      |> Enum.uniq()
      |> Enum.map_reduce(MapSet.new(), fn entry, removed ->
        case perform(action, host_id, entry, removed) do
          {:ok, removed} -> {{entry, :ok}, removed}
          {:error, reason} -> {{entry, {:error, reason}}, removed}
        end
      end)

    %{
      succeeded: for({entry, :ok} <- results, do: entry),
      failed: for({entry, {:error, reason}} <- results, do: {entry, reason})
    }
  end

  defp perform(:delete, host_id, %{"path" => path, "name" => name} = entry, removed)
       when is_binary(path) and is_binary(name) do
    if MapSet.member?(removed, {path, name}) do
      {:ok, removed}
    else
      with {:ok, %{} = result} <- request(host_id, "delete", entry),
           aliases when is_list(aliases) <- Map.get(result, "removed", []) do
        # Two reported roots can be aliases for one directory on the host.
        aliases =
          for %{"path" => root, "name" => ^name} <- aliases, is_binary(root), do: {root, name}

        {:ok, Enum.into([{path, name} | aliases], removed)}
      else
        {:error, _} = error -> error
        _ -> {:error, :invalid_response}
      end
    end
  end

  defp perform(:upload, host_id, %{"path" => path, "name" => name} = entry, removed)
       when is_binary(path) and is_binary(name) do
    with {:ok, %{"transfer_id" => id} = transfer} <- request(host_id, "export", entry) do
      try do
        with {:ok, chunks} <- download(host_id, transfer),
             {:ok, skill} <- ingest(name, chunks),
             :ok <- commit_upload(host_id, entry, id, skill.slug) do
          {:ok, removed}
        end
      after
        request(host_id, "export_close", %{"transfer_id" => id})
      end
    end
  end

  defp perform(_action, _host_id, _entry, _removed), do: {:error, :invalid_request}

  # Only grant the agent ownership after the full archive has been accepted.
  defp commit_upload(host_id, entry, id, slug) do
    params = Map.merge(entry, %{"transfer_id" => id, "slug" => slug})

    case request(host_id, "export_commit", params) do
      {:ok, %{"managed" => true}} -> :ok
      _ -> {:error, :adoption_failed}
    end
  end

  defp download(host_id, %{"transfer_id" => id, "size" => size, "sha256" => digest})
       when is_binary(id) and is_integer(size) and size in 1..@max_archive_bytes and
              is_binary(digest) do
    with {:ok, chunks} <- fetch_chunks(host_id, id, size, 0, []) do
      if Base.encode16(:crypto.hash(:sha256, chunks), case: :lower) == digest,
        do: {:ok, chunks},
        else: {:error, :checksum_mismatch}
    end
  end

  defp download(_host_id, _transfer), do: {:error, :invalid_response}

  defp fetch_chunks(_host_id, _id, size, size, chunks), do: {:ok, Enum.reverse(chunks)}

  defp fetch_chunks(host_id, id, size, offset, chunks) do
    length = min(size - offset, @chunk_bytes)

    with {:ok, %{"offset" => ^offset, "data" => encoded}} when is_binary(encoded) <-
           request(host_id, "export_chunk", %{"transfer_id" => id, "offset" => offset}),
         true <- byte_size(encoded) == 4 * div(length + 2, 3),
         {:ok, chunk} when byte_size(chunk) == length <- Base.decode64(encoded) do
      fetch_chunks(host_id, id, size, offset + length, [chunk | chunks])
    else
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_response}
    end
  end

  defp ingest(name, chunks) do
    with {:ok, dir} <- TemporaryStorage.directory(System.tmp_dir!(), "backplane-host-upload") do
      try do
        path = Path.join(dir, "skill.tar.gz")

        with :ok <- TemporaryStorage.write_file(path, chunks),
             {:ok, skill} <-
               Skills.ingest_archive(%{path: path, filename: name <> ".tar.gz"}, []) do
          {:ok, skill}
        else
          {:error, {:slug_conflict, _}} -> {:error, :slug_conflict}
          {:error, _reason} -> {:error, :import_failed}
        end
      after
        File.rm_rf(dir)
      end
    end
  end

  defp request(host_id, operation, params) do
    AgentManage.skill_action_request(host_id, Map.put(params, "operation", operation))
  end
end
