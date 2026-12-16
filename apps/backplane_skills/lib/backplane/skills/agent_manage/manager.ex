defmodule Backplane.Skills.AgentManage.Manager do
  @moduledoc false

  use GenServer

  alias Backplane.Skills.HostAuthToken

  @type token_entry :: %{
          id: Ecto.UUID.t(),
          name: String.t(),
          token_hash: String.t()
        }

  def start_link(opts) do
    host = Keyword.fetch!(opts, :host)
    tokens = opts |> Keyword.get(:tokens, []) |> normalize_tokens()

    name =
      {:via, Registry, {Backplane.Skills.AgentManage.Registry, host.id, auth_cache(host, tokens)}}

    GenServer.start_link(__MODULE__, Keyword.put(opts, :tokens, tokens), name: name)
  end

  def register_connection(pid, auth_token, channel_pid, metadata) do
    GenServer.call(pid, {:register_connection, auth_token, channel_pid, metadata})
  end

  def refresh(pid, host, tokens) do
    GenServer.call(pid, {:refresh, host, tokens})
  end

  def snapshot(pid) do
    GenServer.call(pid, :snapshot)
  end

  def update_runtime(pid, runtime, channel_pid) do
    GenServer.call(pid, {:update_runtime, runtime, channel_pid})
  end

  def report_config(pid, config) do
    GenServer.call(pid, {:report_config, config})
  end

  def report_skill_inventory(pid, inventory, channel_pid) do
    GenServer.call(pid, {:report_skill_inventory, inventory, channel_pid})
  end

  def record_sync(pid, payload) do
    GenServer.call(pid, {:record_sync, payload})
  end

  def call_local_tool(pid, tool_name, arguments, timeout) do
    GenServer.call(pid, {:call_local_tool, tool_name, arguments, timeout}, timeout + 1_000)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
  end

  def host_request(pid, kind, request, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    GenServer.call(pid, {:host_request, kind, request, deadline}, timeout + 1_000)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :not_connected}
  end

  def pending?(pid, kind, call_id) do
    GenServer.call(pid, {:pending?, kind, call_id})
  catch
    :exit, _ -> false
  end

  def complete(pid, kind, call_id, result) do
    GenServer.call(pid, {:complete, kind, call_id, result})
  catch
    :exit, _ -> {:error, :not_connected}
  end

  def complete_plugin_call(pid, call_id, payload) do
    GenServer.call(pid, {:complete_plugin_call, call_id, payload})
  end

  def disconnect(pid) do
    GenServer.call(pid, :disconnect)
  end

  @impl true
  def init(opts) do
    host = Keyword.fetch!(opts, :host)
    tokens = opts |> Keyword.get(:tokens, []) |> normalize_tokens()

    {:ok,
     %{
       host: host,
       tokens: tokens,
       auth_token_id: nil,
       channel_pid: nil,
       monitor_ref: nil,
       status: :offline,
       connected_at: nil,
       connect_ip: nil,
       connect_ip_source: nil,
       runtime: %{},
       last_heartbeat_at: nil,
       config: nil,
       config_reported_at: nil,
       last_sync: nil,
       last_error: nil,
       config_file_supported: false,
       pending_config_calls: %{},
       pending_plugin_calls: %{}
     }}
  end

  @impl true
  def handle_call({:register_connection, auth_token, channel_pid, metadata}, _from, state) do
    if Enum.any?(state.tokens, &(&1.id == auth_token.id)) do
      state =
        state
        |> remove_connection(notify?: true, reason: :replaced)
        |> put_connection(auth_token, channel_pid, metadata)

      broadcast_changed()
      {:reply, :ok, state}
    else
      {:reply, {:error, :unauthorized}, state}
    end
  end

  def handle_call({:refresh, host, tokens}, _from, state) do
    tokens = normalize_tokens(tokens)
    update_auth_cache(host, tokens)

    state = %{state | host: host, tokens: tokens}
    broadcast_changed()
    {:reply, :ok, state}
  end

  def handle_call(:snapshot, _from, state) do
    {:reply, public_entry(state), state}
  end

  def handle_call({report, _payload, channel_pid}, _from, state)
      when report in [:update_runtime, :report_skill_inventory] and is_pid(channel_pid) and
             channel_pid != state.channel_pid do
    {:reply, {:error, :not_connected}, state}
  end

  def handle_call({:update_runtime, runtime, _channel_pid}, _from, state) do
    stored_runtime =
      state.runtime
      |> discard_omitted_reports(runtime)
      |> Map.merge(runtime)

    state = %{
      state
      | runtime: stored_runtime,
        last_heartbeat_at: DateTime.utc_now()
    }

    broadcast_changed()
    {:reply, :ok, state}
  end

  def handle_call({:report_config, config}, _from, state) do
    state = %{state | config: config, config_reported_at: DateTime.utc_now()}
    broadcast_changed()
    {:reply, :ok, state}
  end

  def handle_call({:report_skill_inventory, inventory, channel_pid}, _from, state) do
    state =
      Map.merge(state, %{
        skill_inventory: inventory,
        skill_inventory_current: is_pid(channel_pid) and channel_pid == state.channel_pid,
        skill_inventory_reported_at: DateTime.utc_now()
      })

    broadcast_changed()
    {:reply, :ok, state}
  end

  def handle_call({:record_sync, payload}, _from, state) do
    state = %{state | last_sync: DateTime.utc_now(), last_error: sync_error(payload)}
    broadcast_changed()
    {:reply, :ok, state}
  end

  def handle_call({:call_local_tool, tool_name, arguments, timeout}, from, state) do
    if state.status == :online and is_pid(state.channel_pid) do
      start_call(
        state,
        :pending_plugin_calls,
        "plugin_call",
        %{"name" => tool_name, "arguments" => arguments},
        from,
        timeout
      )
    else
      {:reply, {:error, :not_connected}, state}
    end
  end

  def handle_call({:complete_plugin_call, call_id, payload}, _from, state) do
    finish_call(state, :pending_plugin_calls, call_id, normalize_plugin_reply(payload))
  end

  def handle_call({:host_request, kind, request, deadline}, from, state) do
    timeout = deadline - System.monotonic_time(:millisecond)

    cond do
      timeout <= 0 ->
        {:reply, {:error, :timeout}, state}

      state.status != :online ->
        {:reply, {:error, :not_connected}, state}

      !Map.get(state, capability(kind, request), false) ->
        {:reply, {:error, :unsupported}, state}

      kind == :skill_action and skill_action_busy?(state, request) ->
        {:reply, {:error, :busy}, state}

      kind == :skill_action and not admitted_skill_action?(state, request) ->
        {:reply, {:error, :not_reported}, state}

      true ->
        start_call(state, pending_field(kind), event(kind), request, from, timeout)
    end
  end

  def handle_call({:pending?, kind, call_id}, {channel, _}, state) do
    pending? =
      state.channel_pid == channel and
        Map.has_key?(Map.get(state, pending_field(kind), %{}), call_id)

    {:reply, pending?, state}
  end

  def handle_call(
        {:complete, kind, call_id, result},
        {channel, _},
        %{channel_pid: channel} = state
      ) do
    finish_call(state, pending_field(kind), call_id, result)
  end

  def handle_call({:complete, _kind, _call_id, _result}, _from, state) do
    {:reply, {:error, :not_connected}, state}
  end

  def handle_call(:disconnect, _from, state) do
    state = remove_connection(state, notify?: true, reason: :explicit)
    broadcast_changed()
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(
        {:DOWN, monitor_ref, :process, _pid, reason},
        %{monitor_ref: monitor_ref} = state
      ) do
    state = remove_connection(state, notify?: false, reason: reason)
    broadcast_changed()
    {:noreply, state}
  end

  def handle_info({:plugin_call_timeout, call_id}, state) do
    handle_info({:host_call_timeout, :pending_plugin_calls, call_id}, state)
  end

  def handle_info({:host_call_timeout, field, call_id}, state) do
    {:reply, _, state} = finish_call(state, field, call_id, {:error, :timeout})
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp capability(:skill_action, request),
    do: if(skill_control?(request), do: :skill_controls_supported, else: :skill_actions_supported)

  defp capability(:config_file, _request), do: :config_file_supported
  defp pending_field(:skill_action), do: :pending_skill_calls
  defp pending_field(:config_file), do: :pending_config_calls
  defp event(:skill_action), do: "skill_action_request"
  defp event(:config_file), do: "config_file_request"

  defp skill_control?(%{"operation" => op}), do: op in ["refresh", "sync", "reset"]

  defp skill_action_busy?(state, request) do
    # Individual deletes run outside the worker that stages a reset.
    Enum.any?(Map.get(state, :pending_skill_calls, %{}), fn {_id, {{_from, pending}, _timer}} ->
      (skill_control?(request) and skill_control?(pending)) or
        (request["operation"] == "reset" and pending["operation"] in ["delete", "export_commit"]) or
        (pending["operation"] == "reset" and request["operation"] in ["delete", "export_commit"])
    end)
  end

  defp admitted_skill_action?(state, %{"operation" => "reset", "revision" => revision}) do
    Map.get(state, :skill_actions_supported, false) and
      Map.get(state, :skill_inventory_current, false) and
      match?(%{"reset_revision" => ^revision, "truncated" => false}, state.skill_inventory)
  end

  defp admitted_skill_action?(state, %{"operation" => operation, "path" => path, "name" => name})
       when operation in ["export", "delete", "export_commit"] do
    Map.get(state, :skill_inventory_current, false) and
      (operation != "export_commit" or path in state.skill_inventory["active_directories"]) and
      Enum.any?(state.skill_inventory["directories"], fn directory ->
        directory["status"] == "available" and directory["path"] == path and
          Enum.any?(directory["skills"], &(&1["name"] == name))
      end)
  end

  # Refresh and sync do not require an inventory. Transfer IDs belong to the current channel.
  defp admitted_skill_action?(_state, %{"operation" => op} = request),
    do: skill_control?(request) or op in ["export_chunk", "export_close"]

  defp start_call(state, field, event, request, from, timeout) do
    call_id = Ecto.UUID.generate()

    case push_module().push(state.channel_pid, event, Map.put(request, "call_id", call_id)) do
      :ok ->
        timer = Process.send_after(self(), {:host_call_timeout, field, call_id}, timeout)
        recipient = if field == :pending_skill_calls, do: {from, request}, else: from
        pending = Map.put(Map.get(state, field, %{}), call_id, {recipient, timer})
        {:noreply, Map.put(state, field, pending)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}

      other ->
        {:reply, {:error, {:unexpected_push_reply, other}}, state}
    end
  end

  defp finish_call(state, field, call_id, reply) do
    case Map.pop(Map.get(state, field, %{}), call_id) do
      {{recipient, timer}, pending} ->
        Process.cancel_timer(timer)
        state = Map.put(state, field, pending)
        {from, reply, state} = prepare_reply(field, recipient, reply, state)
        GenServer.reply(from, reply)
        {:reply, :ok, state}

      {nil, _pending} ->
        {:reply, {:error, :not_found}, state}
    end
  end

  defp prepare_reply(:pending_skill_calls, {from, request}, payload, state)
       when is_map(payload) do
    {reply, state} = skill_reply(request, payload, state)
    {from, reply, state}
  end

  defp prepare_reply(:pending_skill_calls, {from, _request}, error, state),
    do: {from, error, state}

  defp prepare_reply(_field, from, reply, state), do: {from, reply, state}

  @skill_errors ~w(unauthorized not_reported stale_skill unsafe_path inventory_changed delete_failed cleanup_failed recovery_needed export_failed transfer_busy invalid_transfer invalid_offset invalid_request too_large unavailable refresh_failed sync_failed busy)a

  defp skill_reply(_, %{"ok" => false, "error" => code}, state) do
    error = Enum.find(@skill_errors, :invalid_response, &(Atom.to_string(&1) == code))
    {{:error, error}, state}
  end

  defp skill_reply(%{"operation" => "refresh"}, %{"ok" => true, "result" => result}, state)
       when is_map(result),
       do: {{:ok, %{}}, state}

  defp skill_reply(%{"operation" => op}, %{"ok" => true, "result" => result}, state)
       when op in ["sync", "reset"] and is_map(result) do
    keys = ~w(installed updated removed unchanged conflicts failed)

    if Enum.all?(keys, fn key -> is_integer(result[key]) and result[key] >= 0 end),
      do: {{:ok, Map.take(result, keys)}, state},
      else: {{:error, :invalid_response}, state}
  end

  defp skill_reply(
         %{"operation" => "delete", "path" => path, "name" => name},
         %{"ok" => true, "result" => result},
         state
       )
       when is_map(result) do
    aliases = Map.get(result, "removed", [])

    if is_list(aliases) and length(aliases) <= 50 do
      paths = MapSet.new([path | for(%{"name" => ^name, "path" => root} <- aliases, do: root)])

      {directories, removed} =
        Enum.map_reduce(state.skill_inventory["directories"], [], fn directory, removed ->
          root = directory["path"]

          if directory["status"] == "available" and MapSet.member?(paths, root) and
               Enum.any?(directory["skills"], &(&1["name"] == name)) do
            directory =
              Map.update!(
                directory,
                "skills",
                &Enum.reject(&1, fn row -> row["name"] == name end)
              )

            {directory, [%{"path" => root, "name" => name} | removed]}
          else
            {directory, removed}
          end
        end)

      inventory =
        state.skill_inventory
        |> Map.put("directories", directories)
        |> Map.delete("reset_revision")

      state = Map.put(state, :skill_inventory, inventory)
      broadcast_changed()
      {{:ok, %{"removed" => Enum.reverse(removed)}}, state}
    else
      {{:error, :invalid_response}, state}
    end
  end

  defp skill_reply(
         %{"operation" => "export"},
         %{
           "ok" => true,
           "result" => %{"transfer_id" => id, "size" => size, "sha256" => sha} = result
         },
         state
       )
       when is_binary(id) and byte_size(id) in 1..128 and is_integer(size) and
              size in 1..16_777_216 and
              is_binary(sha) and byte_size(sha) == 64 do
    if String.match?(sha, ~r/\A[0-9a-f]{64}\z/),
      do: {{:ok, Map.take(result, ~w(transfer_id size sha256))}, state},
      else: {{:error, :invalid_response}, state}
  end

  defp skill_reply(
         %{"operation" => "export_chunk", "offset" => offset},
         %{"ok" => true, "result" => %{"offset" => offset, "data" => data}},
         state
       )
       when is_binary(data) and byte_size(data) in 1..262_144 do
    {{:ok, %{"offset" => offset, "data" => data}}, state}
  end

  defp skill_reply(
         %{"operation" => "export_commit", "path" => path, "name" => name} = request,
         %{"ok" => true, "result" => %{"managed" => true}},
         state
       ) do
    if admitted_skill_action?(state, request) do
      inventory =
        state.skill_inventory
        |> update_in(
          [
            "directories",
            Access.filter(&(&1["path"] == path)),
            "skills",
            Access.filter(&(&1["name"] == name))
          ],
          &Map.put(&1, "managed", true)
        )
        |> Map.delete("reset_revision")

      broadcast_changed()
      {{:ok, %{"managed" => true}}, %{state | skill_inventory: inventory}}
    else
      {{:error, :not_reported}, state}
    end
  end

  defp skill_reply(%{"operation" => "export_close"}, %{"ok" => true, "result" => result}, state)
       when is_map(result),
       do: {{:ok, %{}}, state}

  defp skill_reply(_, _, state), do: {{:error, :invalid_response}, state}

  defp put_connection(state, auth_token, channel_pid, metadata) do
    monitor_ref = Process.monitor(channel_pid)
    now = DateTime.utc_now()

    :telemetry.execute(
      [:backplane, :host_agent, :connect],
      %{system_time: System.system_time()},
      %{host_id: state.host.id, host_name: state.host.name, auth_token_id: auth_token.id}
    )

    state =
      Map.merge(state, %{
        config_file_supported: metadata[:config_file_supported] == true,
        skill_actions_supported: metadata[:skill_actions_supported] == true,
        skill_controls_supported: metadata[:skill_controls_supported] == true
      })

    %{
      state
      | auth_token_id: auth_token.id,
        channel_pid: channel_pid,
        monitor_ref: monitor_ref,
        status: :online,
        connected_at: now,
        connect_ip: Map.get(metadata, :connect_ip),
        connect_ip_source: Map.get(metadata, :connect_ip_source),
        runtime: mark_capture_disconnected(state.runtime)
    }
  end

  defp discard_omitted_reports(stored_runtime, incoming_runtime) do
    reports = [:capture, :memory, :diagnostics, :channel_rtt_ms, :plugins, :mcp]
    Map.drop(stored_runtime, reports -- Map.keys(incoming_runtime))
  end

  defp mark_capture_disconnected(%{capture: capture} = runtime) when is_map(capture) do
    Map.put(runtime, :capture, Map.put(capture, "connection_state", "disconnected"))
  end

  defp mark_capture_disconnected(runtime), do: runtime

  defp remove_connection(state, opts) do
    if is_reference(state.monitor_ref) do
      Process.demonitor(state.monitor_ref, [:flush])
    end

    if Keyword.get(opts, :notify?, false) and is_pid(state.channel_pid) do
      send(state.channel_pid, :disconnect)
    end

    if state.status == :online do
      :telemetry.execute(
        [:backplane, :host_agent, :disconnect],
        %{system_time: System.system_time()},
        %{
          host_id: state.host.id,
          host_name: state.host.name,
          reason: Keyword.get(opts, :reason, :normal)
        }
      )
    end

    state
    |> reply_pending_calls(:pending_plugin_calls)
    |> reply_pending_calls(:pending_config_calls)
    |> reply_pending_calls(:pending_skill_calls)
    |> Map.put(:skill_actions_supported, false)
    |> Map.put(:skill_controls_supported, false)
    |> Map.put(:skill_inventory_current, false)
    |> Map.put(:config_file_supported, false)
    |> then(fn state ->
      %{
        state
        | auth_token_id: nil,
          channel_pid: nil,
          monitor_ref: nil,
          status: :offline,
          runtime: Map.delete(state.runtime, :channel_rtt_ms)
      }
    end)
  end

  defp public_entry(state) do
    %{
      host: state.host,
      status: state.status,
      config_file_supported: Map.get(state, :config_file_supported, false),
      skill_actions_supported: Map.get(state, :skill_actions_supported, false),
      skill_controls_supported: Map.get(state, :skill_controls_supported, false),
      auth_token_id: state.auth_token_id,
      pid: state.channel_pid,
      connected_at: state.connected_at,
      connect_ip: state.connect_ip,
      connect_ip_source: state.connect_ip_source,
      runtime: state.runtime,
      last_heartbeat_at: state.last_heartbeat_at,
      config: state.config,
      config_reported_at: state.config_reported_at,
      skill_inventory: Map.get(state, :skill_inventory),
      skill_inventory_current: Map.get(state, :skill_inventory_current, false),
      skill_inventory_reported_at: Map.get(state, :skill_inventory_reported_at),
      last_sync: state.last_sync,
      last_error: state.last_error,
      tokens: Enum.map(state.tokens, &Map.take(&1, [:id, :name]))
    }
  end

  defp normalize_tokens(tokens) do
    Enum.map(tokens, fn
      %HostAuthToken{} = token ->
        %{id: token.id, name: token.name, token_hash: token.token_hash}

      %{id: id, name: name, token_hash: token_hash} ->
        %{id: id, name: name, token_hash: token_hash}
    end)
  end

  defp auth_cache(host, tokens) do
    %{host: host, tokens: tokens}
  end

  defp update_auth_cache(host, tokens) do
    Registry.update_value(Backplane.Skills.AgentManage.Registry, host.id, fn _value ->
      auth_cache(host, tokens)
    end)

    :ok
  catch
    :error, :badarg -> :ok
    :exit, _reason -> :ok
  end

  defp sync_error(%{"status" => "failed", "error" => error}), do: error

  defp sync_error(%{"results" => results}) when is_list(results) do
    Enum.find_value(results, fn
      %{"status" => "failed", "error" => error} -> error
      _ -> nil
    end)
  end

  defp sync_error(_payload), do: nil

  defp normalize_plugin_reply(%{"ok" => true, "result" => result}), do: {:ok, result}
  defp normalize_plugin_reply(%{ok: true, result: result}), do: {:ok, result}
  defp normalize_plugin_reply(%{"ok" => false, "error" => error}), do: {:error, error}
  defp normalize_plugin_reply(%{ok: false, error: error}), do: {:error, error}
  defp normalize_plugin_reply(payload), do: {:error, {:unexpected_reply, payload}}

  defp reply_pending_calls(state, field) do
    Enum.reduce(Map.keys(Map.get(state, field, %{})), state, fn call_id, acc ->
      {:reply, :ok, acc} = finish_call(acc, field, call_id, {:error, :not_connected})
      acc
    end)
  end

  defp push_module do
    Application.get_env(
      :backplane_skills,
      :host_agent_channel_push_module,
      Backplane.Skills.AgentManage.ChannelPush
    )
  end

  defp broadcast_changed do
    if Process.whereis(Backplane.PubSub) do
      Phoenix.PubSub.broadcast(Backplane.PubSub, "host_agents:agents", :agents_changed)
    end
  end
end
