defmodule Backplane.Skills.AgentManage do
  @moduledoc """
  Runtime manager facade for durable host agents.

  Durable identity and token assignments stay in PostgreSQL. One manager
  process per durable host caches token hashes, owns the live connection state,
  and publishes runtime updates for the admin UI.
  """

  import Ecto.Query

  alias Backplane.Repo
  alias Backplane.Skills.{Blob, Host, HostAgentToken, HostAuthToken, HostSkillSelection, Hosts}
  alias Backplane.Skills.AgentManage.Manager

  @registry Backplane.Skills.AgentManage.Registry
  @supervisor Backplane.Skills.AgentManage.DynamicSupervisor
  @topic "host_agents:agents"
  @skill_inventory_limit 1500

  def skill_inventory_limit, do: @skill_inventory_limit

  @doc "Subscribe to host-agent manager state changes."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe do
    Phoenix.PubSub.subscribe(Backplane.PubSub, @topic)
  end

  @doc "Start managers for all durable host agents."
  @spec ensure_all_agents() :: :ok | {:error, term()}
  def ensure_all_agents do
    Host
    |> order_by(:name)
    |> Repo.all()
    |> Enum.each(&ensure_agent/1)

    :ok
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc "Ensure a manager exists for `host`."
  @spec ensure_agent(Host.t() | Ecto.UUID.t()) :: {:ok, pid()} | {:error, term()}
  def ensure_agent(%Host{} = host) do
    tokens = tokens_for_host(host.id)
    ensure_agent(host, tokens)
  end

  def ensure_agent(host_id) when is_binary(host_id) do
    case Repo.get(Host, host_id) do
      nil -> {:error, :not_found}
      host -> ensure_agent(host)
    end
  end

  @doc "Stop a host manager if it is running."
  @spec stop_agent(Ecto.UUID.t()) :: :ok
  def stop_agent(host_id) do
    with {:ok, pid} <- lookup(host_id) do
      DynamicSupervisor.terminate_child(@supervisor, pid)
    end

    broadcast_changed()
    :ok
  catch
    :exit, _ -> :ok
  end

  @doc "Refresh host metadata and token hashes from the database."
  @spec refresh_tokens(Host.t() | Ecto.UUID.t()) :: :ok | {:error, term()}
  def refresh_tokens(%Host{} = host), do: refresh_tokens(host.id)

  def refresh_tokens(host_id) when is_binary(host_id) do
    with %Host{} = host <- Repo.get(Host, host_id),
         tokens <- tokens_for_host(host_id),
         {:ok, pid} <- ensure_agent(host, tokens) do
      Manager.refresh(pid, host, tokens)
    else
      nil -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Authenticate a host token against that host manager's cached token hashes."
  @spec authenticate(Ecto.UUID.t(), term()) :: {:ok, Host.t(), map()} | :error
  def authenticate(host_id, token) when is_binary(host_id) and is_binary(token) do
    with {:ok, %{host: %Host{} = host, tokens: tokens}} <- auth_material(host_id),
         {:ok, token_entry} <- verify_token(tokens, token) do
      {:ok, host, token_entry}
    else
      _ -> :error
    end
  end

  def authenticate(_host_id, _token) do
    Bcrypt.no_user_verify()
    :error
  end

  @doc "Revalidate the host assignment of a previously authenticated token."
  def authorized_token?(host_id, token_id) when is_binary(host_id) and is_binary(token_id) do
    case auth_material(host_id) do
      {:ok, %{tokens: tokens}} -> Enum.any?(tokens, &(&1.id == token_id))
      _ -> false
    end
  end

  def authorized_token?(_, _), do: false

  @doc "Register a channel process as the current connection for a host."
  @spec register_connection(Host.t(), HostAuthToken.t() | map(), pid(), map()) ::
          :ok | {:error, term()}
  def register_connection(%Host{} = host, auth_token, pid, metadata \\ %{}) when is_pid(pid) do
    with {:ok, manager} <- running_agent(host) do
      Manager.register_connection(manager, auth_token, pid, metadata)
    end
  end

  @doc "Disconnect and forget a live host connection."
  @spec disconnect(Ecto.UUID.t()) :: :ok
  def disconnect(host_id) do
    with {:ok, pid} <- lookup(host_id) do
      Manager.disconnect(pid)
    end

    :ok
  end

  @doc "List all durable host agents with runtime manager state."
  @spec list_agents() :: [map()]
  def list_agents do
    @registry
    |> Registry.select([{{:"$1", :"$2", :_}, [], [:"$2"]}])
    |> Enum.map(&Manager.snapshot/1)
    |> Enum.sort_by(&String.downcase(&1.host.name || ""))
  catch
    :error, :badarg -> []
    :exit, _ -> []
  end

  @doc "Returns a capped runtime snapshot and reports when additional managers exist."
  @spec list_agents(keyword()) :: %{entries: [map()], truncated?: boolean()}
  def list_agents(opts) when is_list(opts) do
    limit = Keyword.get(opts, :limit, 50)

    if is_integer(limit) and limit in 1..100 and Keyword.keys(opts) == [:limit] do
      hosts = Repo.all(from(h in Host, order_by: [asc: h.name, asc: h.id], limit: ^(limit + 1)))

      entries =
        hosts
        |> Enum.take(limit)
        |> Enum.flat_map(fn host ->
          case get_agent(host.id) do
            {:ok, entry} -> [entry]
            {:error, :not_found} -> []
          end
        end)

      %{entries: entries, truncated?: length(hosts) > limit}
    else
      %{entries: [], truncated?: false}
    end
  catch
    :error, :badarg -> %{entries: [], truncated?: false}
    :exit, _ -> %{entries: [], truncated?: false}
  end

  @doc "List connected agents only."
  @spec list_connected() :: [map()]
  def list_connected do
    Enum.filter(list_agents(), &(&1.status == :online))
  end

  @doc "Fetch one manager entry by host ID."
  @spec get_agent(Ecto.UUID.t()) :: {:ok, map()} | {:error, :not_found}
  def get_agent(host_id) do
    with {:ok, pid} <- lookup(host_id) do
      {:ok, Manager.snapshot(pid)}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Update runtime state reported by heartbeat."
  @spec update_runtime(Ecto.UUID.t(), map()) :: :ok | {:error, :invalid_payload | :not_connected}
  @spec update_runtime(Ecto.UUID.t(), map(), pid() | nil) ::
          :ok | {:error, :invalid_payload | :not_connected}
  def update_runtime(host_id, payload, channel_pid \\ nil)

  def update_runtime(host_id, payload, channel_pid) when is_map(payload) do
    with {:ok, runtime} <- normalize_runtime(payload),
         {:ok, pid} <- lookup(host_id) do
      Manager.update_runtime(pid, runtime, channel_pid)
    else
      {:error, :invalid_payload} = error -> error
      {:error, :not_found} -> {:error, :not_connected}
    end
  end

  def update_runtime(_host_id, _payload, _channel_pid), do: {:error, :invalid_payload}

  @doc "Store latest runtime config reported by a connected host agent."
  @spec report_config(Ecto.UUID.t(), map()) :: :ok | {:error, :invalid_payload | :not_connected}
  def report_config(host_id, config) when is_map(config) do
    with {:ok, config} <- normalize_config(config),
         {:ok, pid} <- lookup(host_id) do
      Manager.report_config(pid, config)
    else
      {:error, :invalid_payload} = error -> error
      _ -> {:error, :not_connected}
    end
  end

  def report_config(_host_id, _config), do: {:error, :invalid_payload}

  @doc "Store the latest on-disk skill inventory from a host."
  def report_skill_inventory(host_id, inventory, channel_pid \\ nil)

  def report_skill_inventory(
        host_id,
        %{"directories" => directories, "truncated" => truncated} = inventory,
        channel_pid
      )
      when is_list(directories) and length(directories) <= 50 and is_boolean(truncated) do
    with true <- Enum.all?(directories, &valid_skill_directory?/1),
         true <- Enum.sum(Enum.map(directories, &length(&1["skills"]))) <= @skill_inventory_limit,
         {:ok, active_directories} <- active_directories(inventory),
         {:ok, pid} <- lookup(host_id) do
      directories =
        Enum.map(directories, fn directory ->
          skills =
            Enum.map(
              directory["skills"],
              &Map.take(&1, ~w(name managed disable_model_invocation))
            )

          directory |> Map.take(["path", "status"]) |> Map.put("skills", skills)
        end)

      report = %{
        "directories" => directories,
        "active_directory" => List.first(active_directories),
        "active_directories" => active_directories,
        "truncated" => truncated
      }

      report =
        if valid_revision?(inventory["reset_revision"]) do
          Map.put(report, "reset_revision", inventory["reset_revision"])
        else
          report
        end

      Manager.report_skill_inventory(pid, report, channel_pid)
    else
      :error -> {:error, :invalid_payload}
      false -> {:error, :invalid_payload}
      {:error, :not_found} -> {:error, :not_connected}
    end
  end

  def report_skill_inventory(_host_id, _inventory, _channel_pid), do: {:error, :invalid_payload}

  defp active_directories(%{"active_directories" => paths})
       when is_list(paths) and length(paths) <= 50 do
    if Enum.all?(paths, &(inventory_text?(&1, 1024) and Path.type(&1) == :absolute)),
      do: {:ok, Enum.uniq(paths)},
      else: :error
  end

  defp active_directories(%{"active_directories" => _}), do: :error

  defp active_directories(%{"active_directory" => path}) when is_binary(path),
    do: active_directories(%{"active_directories" => [path]})

  defp active_directories(_inventory), do: {:ok, []}

  defp valid_skill_directory?(%{"path" => path, "status" => status, "skills" => skills})
       when is_list(skills) and length(skills) <= @skill_inventory_limit and
              status in ~w(available missing unavailable) do
    inventory_text?(path, 1024) and
      Enum.all?(skills, fn
        %{"name" => name, "managed" => managed} = row when is_boolean(managed) ->
          inventory_text?(name, 255) and
            is_boolean(Map.get(row, "disable_model_invocation", false))

        _ ->
          false
      end)
  end

  defp valid_skill_directory?(_directory), do: false

  defp inventory_text?(text, limit),
    do: is_binary(text) and byte_size(text) in 1..limit and String.valid?(text)

  defp valid_revision?(revision),
    do:
      is_binary(revision) and byte_size(revision) == 64 and
        Regex.match?(~r/\A[0-9a-f]+\z/, revision)

  @doc "Record volatile sync status on the manager."
  @spec record_sync(Ecto.UUID.t(), map()) :: :ok | {:error, :not_connected}
  def record_sync(host_id, payload) when is_map(payload) do
    with {:ok, pid} <- lookup(host_id) do
      Manager.record_sync(pid, payload)
    else
      _ -> {:error, :not_connected}
    end
  end

  def record_sync(_host_id, _payload), do: {:error, :not_connected}

  @config_file_limit 65_536
  @config_file_errors ~w(conflict invalid_config protected_settings too_large unavailable read_only unauthorized)a

  @doc "Read the editable config document from the connected host agent."
  def read_config_file(host_id), do: config_file_request(host_id, %{"operation" => "read"})

  @doc "Save the host agent's config if the on-disk revision still matches."
  def write_config_file(host_id, revision, content)
      when is_binary(content) and byte_size(content) <= @config_file_limit and
             is_binary(revision) and byte_size(revision) in 1..128 do
    config_file_request(host_id, %{
      "operation" => "write",
      "revision" => revision,
      "content" => content
    })
  end

  def write_config_file(_host_id, _revision, content)
      when is_binary(content) and byte_size(content) > @config_file_limit,
      do: {:error, :too_large}

  def write_config_file(_host_id, _revision, _content), do: {:error, :invalid_config}

  defp config_file_request(host_id, request) do
    case lookup(host_id) do
      {:ok, pid} -> Manager.host_request(pid, :config_file, request, 5_000)
      {:error, :not_found} -> {:error, :not_connected}
    end
  end

  @doc "Check that a queued request still belongs to the calling channel."
  def config_file_pending?(host_id, call_id) do
    case lookup(host_id) do
      {:ok, pid} -> Manager.pending?(pid, :config_file, call_id)
      _ -> false
    end
  end

  @doc "Deliver a config file response from the calling authenticated channel process."
  def complete_config_file(host_id, call_id, payload) do
    with {:ok, pid} <- lookup(host_id) do
      Manager.complete(pid, :config_file, call_id, config_file_reply(payload))
    end
  end

  defp config_file_reply(%{
         "ok" => true,
         "result" =>
           %{"path" => path, "format" => format, "revision" => revision, "content" => content} =
             file
       })
       when is_binary(path) and byte_size(path) in 1..4096 and format in ["toml", "yaml"] and
              is_binary(revision) and byte_size(revision) in 1..128 and
              is_binary(content) and byte_size(content) <= @config_file_limit do
    {:ok, Map.take(file, ~w(path format revision content))}
  end

  defp config_file_reply(%{"ok" => false, "error" => code}) do
    {:error, Enum.find(@config_file_errors, :invalid_response, &(Atom.to_string(&1) == code))}
  end

  defp config_file_reply(_payload), do: {:error, :invalid_response}

  @doc "Request an installed-skill operation from the connected agent."
  def skill_action_request(host_id, request) do
    with {:ok, request} <- skill_action(request),
         {:ok, pid} <- lookup(host_id) do
      Manager.host_request(pid, :skill_action, request, skill_action_timeout(request))
    else
      {:error, :not_found} -> {:error, :not_connected}
      error -> error
    end
  end

  defp skill_action_timeout(%{"operation" => op}) when op in ["sync", "reset"],
    do: :timer.minutes(5)

  defp skill_action_timeout(%{"operation" => "refresh"}), do: :timer.minutes(1)
  defp skill_action_timeout(_request), do: 30_000

  defp skill_action(%{"operation" => op}) when op in ["refresh", "sync"],
    do: {:ok, %{"operation" => op}}

  defp skill_action(%{"operation" => "reset", "revision" => revision}) do
    if valid_revision?(revision),
      do: {:ok, %{"operation" => "reset", "revision" => revision}},
      else: {:error, :invalid_request}
  end

  defp skill_action(%{"operation" => op, "path" => path, "name" => name} = request)
       when op in ["export", "delete"] do
    if inventory_text?(path, 1024) and Path.type(path) == :absolute and
         inventory_text?(name, 255) and name not in [".", ".."] and
         not String.contains?(name, ["/", "\0"]) do
      {:ok, Map.take(request, ~w(operation path name))}
    else
      {:error, :invalid_request}
    end
  end

  defp skill_action(
         %{"operation" => "export_commit", "transfer_id" => id, "slug" => name, "name" => name} =
           request
       )
       when is_binary(id) and byte_size(id) in 1..128 do
    with {:ok, _} <- skill_action(%{request | "operation" => "export"}) do
      {:ok, Map.take(request, ~w(operation path name transfer_id slug))}
    end
  end

  defp skill_action(
         %{"operation" => "export_chunk", "transfer_id" => id, "offset" => offset} = request
       )
       when is_binary(id) and byte_size(id) in 1..128 and is_integer(offset) and
              offset in 0..16_777_215,
       do: {:ok, Map.take(request, ~w(operation transfer_id offset))}

  defp skill_action(%{"operation" => "export_close", "transfer_id" => id} = request)
       when is_binary(id) and byte_size(id) in 1..128,
       do: {:ok, Map.take(request, ~w(operation transfer_id))}

  defp skill_action(_), do: {:error, :invalid_request}

  @doc "Check whether a skill action still belongs to this channel."
  def skill_action_pending?(host_id, call_id) do
    case lookup(host_id) do
      {:ok, pid} -> Manager.pending?(pid, :skill_action, call_id)
      _ -> false
    end
  end

  @doc "Deliver a skill action response from the active channel."
  def complete_skill_action(host_id, call_id, payload) when is_map(payload) do
    with {:ok, pid} <- lookup(host_id) do
      Manager.complete(pid, :skill_action, call_id, payload)
    end
  end

  def complete_skill_action(_host_id, _call_id, _payload), do: {:error, :invalid_response}

  @doc "Call a local tool exposed by the connected host agent."
  @spec call_local_tool(Ecto.UUID.t(), String.t(), map(), pos_integer()) ::
          {:ok, term()} | {:error, term()}
  def call_local_tool(host_id, tool_name, arguments, timeout \\ 30_000)
      when is_binary(host_id) and is_binary(tool_name) and is_map(arguments) and
             is_integer(timeout) and timeout > 0 do
    with {:ok, pid} <- lookup(host_id) do
      Manager.call_local_tool(pid, tool_name, arguments, timeout)
    else
      _ -> {:error, :not_connected}
    end
  end

  @doc "Complete a pending local tool call from a connected host agent."
  @spec complete_plugin_call(Ecto.UUID.t(), String.t(), map()) :: :ok | {:error, term()}
  def complete_plugin_call(host_id, call_id, payload)
      when is_binary(host_id) and is_binary(call_id) and is_map(payload) do
    with {:ok, pid} <- lookup(host_id) do
      Manager.complete_plugin_call(pid, call_id, payload)
    else
      _ -> {:error, :not_connected}
    end
  end

  @doc "Return one Base64 bundle chunk for a skill selected by the host."
  def skill_bundle_chunk(host_id, slug_or_id, chunk_index, chunk_size \\ 49_152, checksum \\ nil),
    do:
      skill_bundle_chunk(
        host_id,
        slug_or_id,
        chunk_index,
        chunk_size,
        checksum,
        "skill_bundle.v1"
      )

  @doc "Read a chunk in the representation negotiated by this host connection."
  def skill_bundle_chunk(host_id, slug_or_id, chunk_index, chunk_size, checksum, protocol)
      when is_binary(host_id) and is_binary(slug_or_id) and is_integer(chunk_index) and
             chunk_index >= 0 and is_integer(chunk_size) and chunk_size > 0 and
             (protocol == "skill_bundle.v1" or
                (protocol == "skill_bundle.v2" and chunk_size <= 49_152)) do
    with %Host{} = host <- Hosts.get_host(host_id),
         %{blob_ref: ref} = skill <- HostSkillSelection.deployment(host, slug_or_id),
         true <- is_nil(checksum) or checksum == skill.checksum,
         {:ok, chunk, count} <- Blob.read_chunk(ref, chunk_index, chunk_size) do
      metadata = %{
        "id" => skill.id,
        "slug" => skill.slug,
        "checksum" => skill.checksum,
        "chunk_index" => chunk_index,
        "chunk_count" => count,
        "chunk_size" => chunk_size
      }

      {:ok, Map.merge(metadata, bundle_data(protocol, chunk))}
    else
      nil -> {:error, :not_found}
      false -> {:error, :bundle_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  def skill_bundle_chunk(_, _, _, _, _, _), do: {:error, :invalid_bundle_chunk}

  defp bundle_data("skill_bundle.v2", chunk),
    do: %{"protocol" => "skill_bundle.v2", "encoding" => "binary", "data" => chunk}

  defp bundle_data("skill_bundle.v1", chunk),
    do: %{"encoding" => "base64", "data" => Base.encode64(chunk)}

  @doc "Stop all managers. Intended for tests."
  @spec clear() :: :ok
  def clear do
    @registry
    |> Registry.select([{{:"$1", :"$2", :_}, [], [:"$2"]}])
    |> Enum.each(&DynamicSupervisor.terminate_child(@supervisor, &1))

    broadcast_changed()
    :ok
  catch
    :error, :badarg -> :ok
    :exit, _ -> :ok
  end

  defp ensure_agent(%Host{} = host, tokens) do
    case lookup(host.id) do
      {:ok, pid} ->
        Manager.refresh(pid, host, tokens)
        {:ok, pid}

      {:error, :not_found} ->
        start_child(host, tokens)
    end
  end

  defp start_child(host, tokens) do
    spec = {Manager, host: host, tokens: tokens}

    case DynamicSupervisor.start_child(@supervisor, spec) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  defp running_agent(%Host{} = host) do
    case lookup(host.id) do
      {:ok, pid} -> {:ok, pid}
      {:error, :not_found} -> ensure_agent(host)
    end
  end

  defp lookup(host_id) do
    case Registry.lookup(@registry, host_id) do
      [{pid, _value}] -> {:ok, pid}
      [] -> {:error, :not_found}
    end
  catch
    :error, :badarg -> {:error, :not_found}
  end

  defp auth_material(host_id) do
    case Registry.lookup(@registry, host_id) do
      [{_pid, %{host: %Host{}, tokens: tokens} = value}] when is_list(tokens) ->
        {:ok, value}

      _other ->
        {:error, :not_found}
    end
  catch
    :error, :badarg -> {:error, :not_found}
  end

  defp verify_token(tokens, token) do
    case Enum.find(tokens, &Bcrypt.verify_pass(token, &1.token_hash)) do
      nil ->
        Bcrypt.no_user_verify()
        :error

      token_entry ->
        {:ok, token_entry}
    end
  end

  defp tokens_for_host(host_id) do
    HostAuthToken
    |> join(:inner, [auth_token], agent_token in HostAgentToken,
      on: agent_token.auth_token_id == auth_token.id
    )
    |> where([_auth_token, agent_token], agent_token.host_id == ^host_id)
    |> order_by([auth_token, _agent_token], auth_token.name)
    |> Repo.all()
  end

  defp normalize_runtime(payload) do
    payload = payload |> stringify_keys() |> truncate_memory_error()

    with :ok <- validate_agent_version(payload),
         :ok <- validate_targets(payload),
         :ok <- validate_metadata(payload),
         :ok <- validate_capture(payload),
         {:ok, payload} <- validate_memory(payload) do
      runtime =
        %{}
        |> maybe_put(:status, payload["status"] || "online")
        |> maybe_put(:agent_version, payload["agent_version"])
        |> maybe_put(:channel_rtt_ms, valid_rtt(payload["channel_rtt_ms"]))
        |> maybe_put(:targets, payload["targets"])
        |> maybe_put(:metadata, payload["metadata"])
        |> maybe_put(:capture, payload["capture"])
        |> maybe_put(:memory, payload["memory"])
        |> maybe_put(:diagnostics, diagnostic_health(payload["diagnostics"]))
        |> Map.merge(Backplane.Skills.AgentManage.HostStatusReport.normalize(payload))

      {:ok, runtime}
    end
  end

  @max_error_bytes 1_000

  defp valid_rtt(value), do: if(counter?(value), do: value)

  defp diagnostic_health(%{"status" => status} = health)
       when status in ~w(connected disconnected paused unavailable disabled unauthorized invalid_receipt unsupported_schema unsupported_capability transport_unavailable persistence_unavailable) do
    queue =
      for row <- Enum.take(List.wrap(health["queue"]), 4),
          is_map(row),
          row["state"] in ~w(pending confirmed expired dead_letter) do
        Map.take(row, ~w(state count bytes oldest last_disposition))
        |> Map.filter(fn {key, value} -> key == "state" or (is_integer(value) and value >= 0) end)
      end

    result = %{"status" => status, "queue" => queue}

    case health["max_bytes"] do
      value when is_integer(value) and value > 0 -> Map.put(result, "max_bytes", value)
      _ -> result
    end
  end

  defp diagnostic_health(_), do: nil

  defp truncate_memory_error(%{"memory" => memory} = payload) when is_map(memory) do
    memory =
      Enum.reduce(~w(last_error last_failed_error), memory, fn key, acc ->
        case acc do
          %{^key => error} when is_binary(error) and byte_size(error) > @max_error_bytes ->
            keep = trim_to_valid_utf8(binary_part(error, 0, @max_error_bytes - 3))
            %{acc | key => keep <> "…"}

          _ ->
            acc
        end
      end)

    %{payload | "memory" => memory}
  end

  defp truncate_memory_error(payload), do: payload

  defp trim_to_valid_utf8(<<>>), do: <<>>

  defp trim_to_valid_utf8(binary) do
    if String.valid?(binary),
      do: binary,
      else: trim_to_valid_utf8(binary_part(binary, 0, byte_size(binary) - 1))
  end

  defp validate_agent_version(%{"agent_version" => version})
       when is_binary(version) and byte_size(version) in 1..128,
       do: :ok

  defp validate_agent_version(%{"agent_version" => _version}), do: {:error, :invalid_payload}
  defp validate_agent_version(_payload), do: :ok

  defp validate_targets(%{"targets" => targets}) when not is_list(targets) do
    {:error, :invalid_payload}
  end

  defp validate_targets(_payload), do: :ok

  defp validate_metadata(%{"metadata" => metadata}) when is_map(metadata) do
    case metadata do
      %{"otp_release" => release} when is_binary(release) and map_size(metadata) == 1 -> :ok
      _ -> {:error, :invalid_payload}
    end
  end

  defp validate_metadata(%{"metadata" => _metadata}), do: {:error, :invalid_payload}
  defp validate_metadata(_payload), do: :ok

  defp validate_capture(%{"capture" => capture}) when is_map(capture) do
    allowed =
      MapSet.new(
        ~w(connection_state spool_depth spool_bytes oldest_event_age_ms age_warning captured_count redacted_count rejected_count retry_count dead_letter_count upload_latency_ms ack_latency_ms)
      )

    valid_keys? = Enum.all?(Map.keys(capture), &MapSet.member?(allowed, &1))

    valid_values? =
      Enum.all?(capture, fn
        {"connection_state", value} -> value in ~w(connected disconnected disabled)
        {key, nil} when key != "connection_state" -> true
        {"age_warning", value} -> is_boolean(value)
        {_key, value} -> is_number(value) and value >= 0
      end)

    if valid_keys? and valid_values?, do: :ok, else: {:error, :invalid_payload}
  end

  defp validate_capture(%{"capture" => _capture}), do: {:error, :invalid_payload}
  defp validate_capture(_payload), do: :ok

  @memory_counters ~w(outbox_pending outbox_failed local_records)
  @memory_errors ~w(last_error last_failed_error)
  @memory_keys ["status", "last_sync_at" | @memory_counters ++ @memory_errors]

  # Unknown keys are dropped rather than rejected so a newer host agent can
  # report extra fields during a rolling upgrade.
  defp validate_memory(%{"memory" => memory} = payload) when is_map(memory) do
    memory = Map.take(memory, @memory_keys)

    valid =
      bounded_payload?(memory) and
        Enum.all?(memory, fn
          {"status", value} -> value in ~w(available unavailable disabled)
          {"last_sync_at", value} -> timestamp?(value)
          {key, value} when key in @memory_errors -> memory_error?(value)
          {_counter, value} -> counter?(value)
        end)

    if valid, do: {:ok, %{payload | "memory" => memory}}, else: {:error, :invalid_payload}
  end

  defp validate_memory(%{"memory" => _}), do: {:error, :invalid_payload}
  defp validate_memory(payload), do: {:ok, payload}

  defp memory_error?(value), do: is_nil(value) or (is_binary(value) and byte_size(value) <= 1_024)

  defp counter?(nil), do: true

  defp counter?(value),
    do: is_integer(value) and value >= 0 and value <= 9_223_372_036_854_775_807

  defp timestamp?(nil), do: true

  defp timestamp?(value) when is_binary(value) and byte_size(value) <= 64 do
    match?({:ok, _, _}, DateTime.from_iso8601(value))
  end

  defp timestamp?(_), do: false

  defp bounded_payload?(payload) do
    byte_size(Formata.JSON.encode!(payload)) <= 32_768
  rescue
    _ -> false
  end

  defp normalize_config(config) do
    config = stringify_keys(config)
    sections = ~w(agent memory capture telemetry)

    valid =
      bounded_payload?(config) and
        Enum.all?(sections, &(not Map.has_key?(config, &1) or is_map(config[&1]))) and
        timestamp?(config["local_settings_applied_at"]) and
        (not Map.has_key?(config, "targets") or
           (is_list(config["targets"]) and length(config["targets"]) <= 50 and
              Enum.all?(config["targets"], &is_map/1)))

    if valid do
      agent =
        safe_config_section(
          config["agent"],
          ~w(host_id machine_name hub_url wire_format interval_ms manifest_path work_dir http_bind http_port)
        )

      agent =
        if is_binary(agent["hub_url"]),
          do:
            Map.update!(agent, "hub_url", fn value ->
              value
              |> URI.parse()
              |> Map.merge(%{userinfo: nil, query: nil, fragment: nil})
              |> URI.to_string()
            end),
          else: agent

      agent =
        if get_in(config, ["agent", "token"]),
          do: Map.put(agent, "token", "REDACTED"),
          else: agent

      {:ok,
       %{
         "agent" => agent,
         "memory" => safe_memory_settings(config["memory"]),
         "capture" =>
           safe_config_section(
             config["capture"],
             ~w(enabled db_path upload_interval_ms batch_size batch_bytes spool_max_bytes spool_max_age_days retry_base_ms retry_max_ms compaction_batch_size)
           ),
         "telemetry" =>
           safe_config_section(
             config["telemetry"],
             ~w(enabled dir sync_interval_ms sync_batch_size retention_days)
           ),
         "targets" =>
           Enum.map(
             config["targets"] || [],
             &safe_config_section(&1, ~w(name runtime path enabled))
           ),
         "local_settings_applied_at" => config["local_settings_applied_at"]
       }}
    else
      {:error, :invalid_payload}
    end
  end

  defp safe_memory_settings(memory),
    do: safe_config_section(memory, ~w(enabled db_path sync_interval_ms sync_batch_size))

  defp safe_config_section(section, keys) do
    (section || %{})
    |> Map.take(keys)
    |> Map.filter(fn {_key, value} ->
      is_boolean(value) or is_integer(value) or (is_binary(value) and byte_size(value) <= 4096)
    end)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp stringify_keys(value) when is_map(value) do
    Map.new(value, fn {key, value} -> {to_string(key), stringify_keys(value)} end)
  end

  defp stringify_keys(values) when is_list(values), do: Enum.map(values, &stringify_keys/1)
  defp stringify_keys(value), do: value

  defp broadcast_changed do
    if Process.whereis(Backplane.PubSub) do
      Phoenix.PubSub.broadcast(Backplane.PubSub, @topic, :agents_changed)
    end
  end
end
