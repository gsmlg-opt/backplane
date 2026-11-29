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

  def update_runtime(pid, runtime) do
    GenServer.call(pid, {:update_runtime, runtime})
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

  def skill_action_request(pid, request, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    GenServer.call(pid, {:skill_action_request, request, deadline}, timeout + 1_000)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :not_connected}
  end

  def skill_action_pending?(pid, call_id) do
    GenServer.call(pid, {:skill_action_pending?, call_id})
  catch
    :exit, _ -> false
  end

  def complete_skill_action(pid, call_id, result) do
    GenServer.call(pid, {:complete_skill_action, call_id, result})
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

  def handle_call({:update_runtime, runtime}, _from, state) do
    stored_runtime =
      state.runtime
      |> discard_omitted_capture(runtime)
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

  def handle_call({:report_skill_inventory, _inventory, channel_pid}, _from, state)
      when is_pid(channel_pid) and channel_pid != state.channel_pid do
    {:reply, {:error, :not_connected}, state}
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
      call_id = Ecto.UUID.generate()
      payload = %{"call_id" => call_id, "name" => tool_name, "arguments" => arguments}

      case push_module().push(state.channel_pid, "plugin_call", payload) do
        :ok ->
          timer = Process.send_after(self(), {:plugin_call_timeout, call_id}, timeout)
          pending = Map.put(state.pending_plugin_calls, call_id, {from, timer})
          {:noreply, %{state | pending_plugin_calls: pending}}

        {:error, reason} ->
          {:reply, {:error, reason}, state}

        other ->
          {:reply, {:error, {:unexpected_push_reply, other}}, state}
      end
    else
      {:reply, {:error, :not_connected}, state}
    end
  end

  def handle_call({:complete_plugin_call, call_id, payload}, _from, state) do
    case Map.pop(state.pending_plugin_calls, call_id) do
      {{from, timer}, pending} ->
        Process.cancel_timer(timer)
        GenServer.reply(from, normalize_plugin_reply(payload))
        {:reply, :ok, %{state | pending_plugin_calls: pending}}

      {nil, _pending} ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:skill_action_request, request, deadline}, from, state) do
    timeout = deadline - System.monotonic_time(:millisecond)

    cond do
      timeout <= 0 ->
        {:reply, {:error, :timeout}, state}

      state.status != :online ->
        {:reply, {:error, :not_connected}, state}

      !Map.get(state, capability(request), false) ->
        {:reply, {:error, :unsupported}, state}

      skill_control?(request) and skill_control_pending?(state) ->
        {:reply, {:error, :busy}, state}

      not admitted_skill_action?(state, request) ->
        {:reply, {:error, :not_reported}, state}

      true ->
        start_skill_call(state, request, from, timeout)
    end
  end

  def handle_call({:skill_action_pending?, call_id}, {channel, _}, state) do
    pending? =
      state.channel_pid == channel and
        Map.has_key?(Map.get(state, :pending_skill_calls, %{}), call_id)

    {:reply, pending?, state}
  end

  def handle_call(
        {:complete_skill_action, call_id, result},
        {channel, _},
        %{channel_pid: channel} = state
      ) do
    finish_skill_call(state, call_id, result)
  end

  def handle_call({:complete_skill_action, _call_id, _result}, _from, state) do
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
    case Map.pop(state.pending_plugin_calls, call_id) do
      {{from, _timer}, pending} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | pending_plugin_calls: pending}}

      {nil, _pending} ->
        {:noreply, state}
    end
  end

  def handle_info({:skill_call_timeout, call_id}, state) do
    {:reply, _, state} = finish_skill_call(state, call_id, {:error, :timeout})
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp capability(request),
    do: if(skill_control?(request), do: :skill_controls_supported, else: :skill_actions_supported)

  defp skill_control?(%{"operation" => op}), do: op in ["refresh", "sync"]

  defp skill_control_pending?(state) do
    Enum.any?(Map.get(state, :pending_skill_calls, %{}), fn {_id, {{_from, request}, _timer}} ->
      skill_control?(request)
    end)
  end

  defp admitted_skill_action?(state, %{"operation" => operation, "path" => path, "name" => name})
       when operation in ["export", "delete"] do
    Map.get(state, :skill_inventory_current, false) and
      Enum.any?(state.skill_inventory["directories"], fn directory ->
        directory["status"] == "available" and directory["path"] == path and
          Enum.any?(directory["skills"], &(&1["name"] == name))
      end)
  end

  # Controls do not require an inventory. Transfer IDs belong to the current agent channel.
  defp admitted_skill_action?(_state, %{"operation" => op} = request),
    do: skill_control?(request) or op in ["export_chunk", "export_close"]

  defp start_skill_call(state, request, from, timeout) do
    call_id = Ecto.UUID.generate()

    case push_module().push(
           state.channel_pid,
           "skill_action_request",
           Map.put(request, "call_id", call_id)
         ) do
      :ok ->
        timer = Process.send_after(self(), {:skill_call_timeout, call_id}, timeout)

        pending =
          Map.put(Map.get(state, :pending_skill_calls, %{}), call_id, {{from, request}, timer})

        {:noreply, Map.put(state, :pending_skill_calls, pending)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}

      other ->
        {:reply, {:error, {:unexpected_push_reply, other}}, state}
    end
  end

  defp finish_skill_call(state, call_id, reply) do
    case Map.pop(Map.get(state, :pending_skill_calls, %{}), call_id) do
      {{{from, request}, timer}, pending} ->
        Process.cancel_timer(timer)
        state = Map.put(state, :pending_skill_calls, pending)
        {reply, state} = skill_reply(request, reply, state)
        GenServer.reply(from, reply)
        {:reply, :ok, state}

      {nil, _pending} ->
        {:reply, {:error, :not_found}, state}
    end
  end

  @skill_errors ~w(unauthorized not_reported stale_skill unsafe_path delete_failed export_failed transfer_busy invalid_transfer invalid_offset invalid_request too_large unavailable refresh_failed sync_failed busy)a

  defp skill_reply(_request, {:error, _} = error, state), do: {error, state}

  defp skill_reply(_, %{"ok" => false, "error" => code}, state) do
    error = Enum.find(@skill_errors, :invalid_response, &(Atom.to_string(&1) == code))
    {{:error, error}, state}
  end

  defp skill_reply(%{"operation" => "refresh"}, %{"ok" => true, "result" => result}, state)
       when is_map(result),
       do: {{:ok, %{}}, state}

  defp skill_reply(%{"operation" => "sync"}, %{"ok" => true, "result" => result}, state)
       when is_map(result) do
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

      state = put_in(state, [:skill_inventory, "directories"], directories)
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

  defp discard_omitted_capture(stored_runtime, incoming_runtime) do
    Enum.reduce([:capture, :memory, :diagnostics], stored_runtime, fn key, runtime ->
      if Map.has_key?(incoming_runtime, key), do: runtime, else: Map.delete(runtime, key)
    end)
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
    |> reply_pending_plugin_calls({:error, :not_connected})
    |> reply_pending_skill_calls()
    |> Map.put(:skill_actions_supported, false)
    |> Map.put(:skill_controls_supported, false)
    |> Map.put(:skill_inventory_current, false)
    |> then(fn state ->
      %{
        state
        | auth_token_id: nil,
          channel_pid: nil,
          monitor_ref: nil,
          status: :offline,
          pending_plugin_calls: %{}
      }
    end)
  end

  defp public_entry(state) do
    %{
      host: state.host,
      status: state.status,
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

  defp reply_pending_plugin_calls(state, reply) do
    Enum.each(state.pending_plugin_calls, fn {_call_id, {from, timer}} ->
      Process.cancel_timer(timer)
      GenServer.reply(from, reply)
    end)

    state
  end

  defp reply_pending_skill_calls(state) do
    Enum.reduce(Map.keys(Map.get(state, :pending_skill_calls, %{})), state, fn call_id, acc ->
      {:reply, :ok, acc} = finish_skill_call(acc, call_id, {:error, :not_connected})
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
