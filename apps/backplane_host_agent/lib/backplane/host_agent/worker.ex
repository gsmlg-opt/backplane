defmodule Backplane.HostAgent.Worker do
  @moduledoc false

  use GenServer

  require Logger

  defguardp channel_exit_reason(reason)
            when is_tuple(reason) and tuple_size(reason) == 2 and elem(reason, 0) == :channel_exit

  alias Backplane.HostAgent.{
    Channel,
    Config,
    ConfiguredMCP,
    Connector,
    HttpServer,
    Installer,
    Manifest,
    MemoryProxy,
    Reconciler,
    Reporter,
    SkillActions,
    SkillInventory
  }

  alias Backplane.HostAgent.Memory.{CapturePolicy, CaptureSupervisor}
  alias Backplane.HostAgent.Memory.OutboxSync
  alias Backplane.HostAgent.Memory.Supervisor, as: MemorySupervisor
  alias Backplane.HostAgent.TraceSupervisor

  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  def sync_now do
    GenServer.call(__MODULE__, :sync_now)
  end

  def status do
    GenServer.call(__MODULE__, :status)
  end

  def run_once(%{channel: channel, config: config} = state)
      when not is_nil(channel) and not is_nil(config) do
    channel_module = Map.get(state, :channel_module, Channel)
    started_at = DateTime.utc_now()

    config_report = Reporter.config_report(config, state)

    {channel_rtt_ms, config_reply} =
      :timer.tc(
        fn -> push(channel_module, channel, "config_report", config_report) end,
        :millisecond
      )

    with {:ok, reply} <- config_reply,
         :ok <- CapturePolicy.apply_reply(config, reply),
         heartbeat = Map.put(Reporter.heartbeat(config), "channel_rtt_ms", channel_rtt_ms),
         {:ok, _reply} <- push(channel_module, channel, "heartbeat", heartbeat),
         {:ok, desired_state} <- desired_state(state),
         :ok <- ConfiguredMCP.apply_desired(desired_state),
         {:ok, effective_config} <- SkillInventory.deployment_config(config, desired_state),
         {:ok, status, results, _inventory} <-
           reconcile_skills(state, desired_state, effective_config, started_at,
             report_inventory?: field(desired_state, :report_skill_inventory) == true
           ) do
      finish_run(state, status, results)
    else
      {:error, reason} -> fail_run(state, reason)
    end
  end

  def run_once(state) do
    fail_run(state, :not_configured)
  end

  defp reconcile_skills(state, desired, effective, started_at, opts) do
    with {:ok, manifest} <- read_manifest(state.config) do
      actions = plan_skills(desired, manifest, effective)
      results = execute_actions(actions, %{state | config: effective})
      status = sync_status(results)
      inventory = if opts[:report_inventory?], do: report_inventory(state, effective), else: :ok

      with {:ok, _} <-
             push(
               Map.get(state, :channel_module, Channel),
               state.channel,
               "sync_result",
               Reporter.sync_result(status, results, started_at)
             ),
           :ok <- maybe_write_manifest(state.config, manifest, actions, results, status) do
        {:ok, status, results, inventory}
      end
    end
  end

  defp report_inventory(state, effective) do
    {inventory, entries} =
      state.config |> SkillInventory.scan(effective) |> SkillActions.snapshot()

    with {:ok, _} <-
           push(
             Map.get(state, :channel_module, Channel),
             state.channel,
             "skill_inventory",
             inventory
           ) do
      SkillActions.report(state.channel, entries)
    end
  end

  defp plan_skills(desired_state, manifest, config) do
    if field(config, :targets, []) == [] do
      []
    else
      desired = skills(desired_state)

      desired =
        if field(desired_state, :report_skill_inventory) == true or
             field(config, :skill_directory_override) == true do
          paths = SkillInventory.target_paths(config)
          Enum.map(desired, &Map.put(&1, "target_paths", Map.take(paths, targets(&1))))
        else
          desired
        end

      Reconciler.plan(desired, manifest)
    end
  end

  @impl true
  def init(opts), do: with_safe_diagnostics(fn -> init_worker(opts) end)

  defp init_worker(opts) do
    case initial_state(opts) do
      {:continue, state} ->
        {:ok, state, {:continue, :connect}}

      {:ok, state} ->
        {:ok, maybe_schedule_initial_sync(state)}
    end
  end

  @impl true
  def handle_continue(message, state),
    do: with_safe_diagnostics(fn -> continue_worker(message, state) end)

  defp continue_worker(:connect, state), do: connect_or_retry(state)

  @impl true
  def handle_call(message, from, state),
    do: with_safe_diagnostics(fn -> call_worker(message, from, state) end)

  defp call_worker(:sync_now, _from, state) do
    case run_once(state) do
      {:ok, updated_state} -> {:reply, :ok, updated_state}
      {:error, reason, updated_state} -> {:reply, {:error, reason}, updated_state}
    end
  end

  defp call_worker(:status, _from, state) do
    {:reply, state, state}
  end

  @impl true
  def handle_info(message, state),
    do: with_safe_diagnostics(fn -> info_worker(message, state) end)

  defp info_worker(:sync, state) do
    case run_once(state) do
      {:ok, updated_state} -> {:noreply, schedule_next_sync(updated_state)}
      {:error, _reason, updated_state} -> {:noreply, schedule_next_sync(updated_state)}
    end
  end

  defp info_worker({:reload_mcp, channel}, %{channel: channel} = state) when is_pid(channel) do
    case fetch_desired(state) do
      {:ok, desired} ->
        :ok = ConfiguredMCP.apply_desired(desired)
        {:noreply, state}

      {:error, reason} ->
        {:error, _, updated_state} = fail_run(state, reason)
        {:noreply, updated_state}
    end
  end

  defp info_worker({:reload_mcp, _old_channel}, state), do: {:noreply, state}

  defp info_worker({:skill_control, channel, id, op}, state)
       when is_pid(channel) and (op in ["refresh", "sync"] or elem(op, 0) == :reset) do
    response =
      if state.channel == channel and is_map(state.config) and Process.alive?(channel) do
        case skill_control(op, state) do
          {:ok, result} ->
            %{"ok" => true, "result" => result}

          {:error, reason}
          when reason in [:inventory_changed, :delete_failed, :cleanup_failed, :recovery_needed] ->
            %{"ok" => false, "error" => Atom.to_string(reason)}

          {:error, _reason} when is_tuple(op) ->
            %{"ok" => false, "error" => "sync_failed"}

          {:error, _reason} ->
            %{"ok" => false, "error" => op <> "_failed"}
        end
      else
        %{"ok" => false, "error" => "unavailable"}
      end

    Phoenix.SocketClient.Channel.push_async(
      channel,
      "skill_action_result",
      Map.put(response, "call_id", id)
    )

    {:noreply, state}
  end

  defp info_worker(:connect_retry, state) do
    cancel_timer(state.connect_retry_ref)
    connect_or_retry(%{state | connect_retry_ref: nil})
  end

  defp info_worker({:timeout, ref, :connect_retry}, %{connect_retry_ref: ref} = state),
    do: connect_or_retry(%{state | connect_retry_ref: nil})

  defp info_worker({:timeout, _ref, :connect_retry}, state), do: {:noreply, state}

  # The channel library forwards replies to asynchronous pushes to its join
  # caller. They do not own a Worker request and may arrive after replacement.
  defp info_worker(%Phoenix.SocketClient.Message{event: "phx_reply"}, state),
    do: {:noreply, state}

  defp info_worker(
         {:memory_connection_lost, channel},
         %{channel: channel, owns_connection?: true} = state
       ) do
    {:noreply,
     state
     |> retire_connection()
     |> Map.put(:last_error, :not_connected)
     |> schedule_connect_retry()}
  end

  defp info_worker(
         {:socket_client_push_error, channel, _event, reason},
         %{channel: channel} = state
       ) do
    category = if is_atom(reason), do: reason, else: :send_failed
    {:noreply, Map.put(state, :last_error, {:channel_push_failed, category})}
  end

  defp info_worker({:socket_client_push_error, _old_channel, _event, _reason}, state),
    do: {:noreply, state}

  defp info_worker({:memory_connection_lost, _channel}, state), do: {:noreply, state}

  defp info_worker(
         {:DOWN, ref, :process, channel, _reason},
         %{channel_monitor_ref: ref, channel: channel, owns_connection?: true} = state
       ) do
    {:noreply,
     state
     |> retire_connection()
     |> Map.put(:last_error, :not_connected)
     |> schedule_connect_retry()}
  end

  defp info_worker({:DOWN, _ref, :process, _channel, _reason}, state), do: {:noreply, state}

  defp skill_control(op, state) do
    with {:ok, desired} when is_map(desired) <- desired_state(state),
         {:ok, effective} <- SkillInventory.deployment_config(state.config, desired) do
      run_skill_control(op, state, desired, effective)
    else
      _ -> {:error, :invalid_desired_state}
    end
  end

  defp run_skill_control("refresh", state, _desired, effective) do
    with :ok <- report_inventory(state, effective), do: {:ok, %{}}
  end

  defp run_skill_control({:reset, revision}, state, desired, effective) do
    # The worker serializes this operation with scheduled syncs. Only paths
    # from the host's own fresh scan can be staged for initialization.
    with true <- is_list(field(desired, :skills)),
         {:ok, _} <- read_manifest(state.config) do
      inventory = SkillInventory.scan(state.config, effective)

      result =
        SkillActions.reset(inventory, revision, fn ->
          run_skill_control("sync", state, desired, effective)
        end)

      case result do
        {:ok, %{"failed" => 0, "conflicts" => 0}} -> :ok
        _ -> report_inventory(state, effective)
      end

      result
    else
      _ -> {:error, :sync_failed}
    end
  end

  defp run_skill_control("sync", state, desired, effective) do
    with true <- is_list(field(desired, :skills)),
         {:ok, _status, results, :ok} <-
           reconcile_skills(state, desired, effective, DateTime.utc_now(),
             report_inventory?: true
           ) do
      counts = Map.new(~w(installed updated removed unchanged conflicts failed), &{&1, 0})

      {:ok, Map.merge(counts, Enum.frequencies_by(results, &sync_bucket/1))}
    else
      _ -> {:error, :sync_failed}
    end
  end

  defp sync_bucket(%{"status" => "noop"}), do: "unchanged"
  defp sync_bucket(%{"status" => "repaired"}), do: "updated"
  defp sync_bucket(%{"status" => "failed", "error" => "local_skill_conflict"}), do: "conflicts"
  defp sync_bucket(%{"status" => status}), do: status

  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, state} -> {:state, Map.drop(state, [:config, :connect_opts, :history_runtime])}
      {:reason, reason} -> {:reason, diagnostic_reason(reason)}
      {:message, _message} -> {:message, :redacted}
      {:log, _log} -> {:log, []}
      entry -> entry
    end)
  end

  # OTP appends the original callback stack after format_status/1 returns.
  # Remove arguments at the callback boundary so crash reports cannot restore them.
  defp with_safe_diagnostics(callback) do
    callback.()
  catch
    kind, reason ->
      :erlang.raise(kind, diagnostic_reason(reason), diagnostic_stacktrace(__STACKTRACE__))
  end

  defp diagnostic_stacktrace(stacktrace) do
    for {module, function, arguments, location} <- stacktrace do
      arity = if is_list(arguments), do: length(arguments), else: arguments
      {module, function, arity, Keyword.take(location, [:file, :line])}
    end
  end

  defp diagnostic_reason(%{__exception__: true, __struct__: exception}) do
    # Defaults retain the exception type without retaining runtime payloads such
    # as KeyError.term, MatchError.term, or a provider's exception message.
    safe = struct(exception)
    if Map.has_key?(safe, :message), do: Map.put(safe, :message, "details redacted"), else: safe
  end

  defp diagnostic_reason(reason) when is_atom(reason), do: reason

  defp diagnostic_reason(reason) when is_tuple(reason) and is_atom(elem(reason, 0)) do
    reason
    |> Tuple.to_list()
    |> then(fn [tag | args] -> [tag | Enum.map(args, fn _ -> :redacted end)] end)
    |> List.to_tuple()
  end

  defp diagnostic_reason(_reason), do: :redacted

  @impl true
  def terminate(reason, state),
    do: with_safe_diagnostics(fn -> terminate_worker(reason, state) end)

  defp terminate_worker(_reason, state) do
    Backplane.HostAgent.ShellHistory.Runtime.stop(Map.get(state, :history_runtime))
    _state = retire_connection(state)
    Backplane.HostAgent.Diagnostics.Supervisor.stop(Map.get(state, :diagnostics_supervisor))
    memory_proxy_module = Map.get(state, :memory_proxy_module, MemoryProxy)
    _ = Code.ensure_loaded(memory_proxy_module)

    if Map.get(state, :owns_connection?, false) and
         function_exported?(memory_proxy_module, :clear_connection_owner, 1),
       do: memory_proxy_module.clear_connection_owner(self())

    :ok
  end

  defp desired_state(%{desired: desired}) when not is_nil(desired), do: {:ok, desired}

  defp desired_state(state), do: fetch_desired(state)

  defp fetch_desired(%{channel: channel} = state) do
    channel_module = Map.get(state, :channel_module, Channel)

    push(channel_module, channel, "get_desired", %{"skill_directories" => true})
  end

  defp initial_state(opts) do
    if connect_on_start?(opts) do
      {:continue, state_from_opts(Keyword.put(opts, :owns_connection?, true))}
    else
      {:ok, state_from_opts(opts)}
    end
  end

  defp connect_on_start?(opts) do
    Keyword.get(
      opts,
      :connect?,
      is_nil(Keyword.get(opts, :channel)) and is_nil(Keyword.get(opts, :config))
    )
  end

  defp connect_state(opts, state) do
    config_module = Keyword.get(opts, :config_module, Config)
    connector_module = Keyword.get(opts, :connector_module, Connector)

    capture_supervisor_module =
      Keyword.get(opts, :capture_supervisor_module, CaptureSupervisor)

    http_server_module = Keyword.get(opts, :http_server_module, HttpServer)
    memory_proxy_module = Keyword.get(opts, :memory_proxy_module, MemoryProxy)

    config_result =
      case Keyword.get(opts, :config) do
        nil -> config_module.load_default()
        config -> {:ok, config}
      end

    case config_result do
      {:ok, config} ->
        connect_loaded_state(
          state,
          config,
          connector_module,
          capture_supervisor_module,
          http_server_module,
          memory_proxy_module
        )

      {:error, {:missing, path}} ->
        maybe_write_sample(config_module, path)
        {:error, {:missing_config, path}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp connect_loaded_state(
         state,
         config,
         connector_module,
         capture_supervisor_module,
         http_server_module,
         memory_proxy_module
       ) do
    case validate_required_config(config) do
      :ok ->
        state = %{state | config: config}

        case prepare_local_runtime(
               state,
               config,
               capture_supervisor_module,
               http_server_module,
               memory_proxy_module
             ) do
          {:ok, local_state} ->
            case connector_module.connect(config) do
              {:ok, %{channel: channel} = connection} ->
                case set_memory_connection(memory_proxy_module, connection) do
                  :ok ->
                    # Flush the memory outbox now; a no-op when the default-named
                    # OutboxSync is not running (memory disabled).
                    OutboxSync.sync_async()

                    {:ok,
                     %{
                       local_state
                       | channel: channel,
                         capabilities: Map.get(connection, :capabilities, %{}),
                         socket: Map.get(connection, :socket),
                         owns_connection?: true
                     }
                     |> monitor_channel(channel)}

                  {:error, reason} ->
                    retire_unpublished_connection(connection)
                    {:error, reason, local_state}
                end

              {:error, reason} ->
                {:error, reason, local_state}
            end

          {:error, reason, local_state} ->
            {:error, reason, local_state}
        end

      {:error, {:missing_required_config, _fields} = reason} ->
        {:error, reason}
    end
  end

  defp prepare_local_runtime(
         state,
         config,
         capture_supervisor_module,
         http_server_module,
         memory_proxy_module
       ) do
    Backplane.HostAgent.Services.CDP.configure(config)
    configure_memory_router(config)

    diagnostics =
      Backplane.HostAgent.Diagnostics.Supervisor.ensure_started(
        Map.get(config, :diagnostics),
        Map.get(state, :diagnostics_supervisor)
      )

    state = Map.put(state, :diagnostics_supervisor, diagnostics)

    with :ok <- set_connection_owner(memory_proxy_module),
         state = prepare_history(state, config),
         {:ok, state} <-
           start_and_store(state, :capture_supervisor, fn existing_pid ->
             maybe_start_capture(capture_supervisor_module, config, existing_pid)
           end),
         {:ok, state} <-
           start_and_store(state, :memory_supervisor, fn existing_pid ->
             maybe_start_memory(config, existing_pid)
           end),
         {:ok, state} <-
           start_and_store(state, :trace_supervisor, fn existing_pid ->
             maybe_start_trace(config, existing_pid)
           end),
         {:ok, state} <-
           start_and_store(state, :http_supervisor, fn existing_pid ->
             maybe_start_http_server(http_server_module, config, existing_pid)
           end) do
      {:ok, Map.put(state, :local_settings_applied_at, DateTime.to_iso8601(DateTime.utc_now()))}
    else
      {:error, reason, failed_state} -> {:error, reason, failed_state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  # An optional history store must never block the channel, capture or HTTP.
  defp prepare_history(state, config) do
    case Backplane.HostAgent.ShellHistory.Runtime.ensure_started(
           config,
           Map.get(state, :history_runtime)
         ) do
      {:ok, runtime} ->
        Map.put(state, :history_runtime, runtime)

      {:error, _} ->
        Logger.warning("Shell history unavailable on this host")
        Map.put(state, :history_runtime, nil)
    end
  end

  defp start_and_store(state, key, start_fun) do
    case start_fun.(Map.get(state, key)) do
      {:ok, pid} -> {:ok, Map.put(state, key, pid)}
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp state_from_opts(opts) do
    %{
      channel: Keyword.get(opts, :channel),
      capabilities: %{},
      socket: Keyword.get(opts, :socket),
      channel_module: Keyword.get(opts, :channel_module, Channel),
      config: Keyword.get(opts, :config),
      desired: Keyword.get(opts, :desired),
      capture_supervisor: Keyword.get(opts, :capture_supervisor),
      http_supervisor: Keyword.get(opts, :http_supervisor),
      memory_supervisor: Keyword.get(opts, :memory_supervisor),
      trace_supervisor: Keyword.get(opts, :trace_supervisor),
      installer_module: Keyword.get(opts, :installer_module, Installer),
      config_module: Keyword.get(opts, :config_module, Config),
      connector_module: Keyword.get(opts, :connector_module, Connector),
      capture_supervisor_module: Keyword.get(opts, :capture_supervisor_module, CaptureSupervisor),
      http_server_module: Keyword.get(opts, :http_server_module, HttpServer),
      memory_proxy_module: Keyword.get(opts, :memory_proxy_module, MemoryProxy),
      connect_opts: opts,
      owns_connection?: Keyword.get(opts, :owns_connection?, false),
      local_settings_applied_at: nil,
      last_sync: nil,
      last_error: nil,
      sync_on_start?: Keyword.get(opts, :sync_on_start?, true),
      sync_timer_ref: nil,
      connect_retry_ref: nil,
      channel_monitor_ref: nil
    }
  end

  defp monitor_channel(state, channel) do
    if is_reference(state.channel_monitor_ref),
      do: Process.demonitor(state.channel_monitor_ref, [:flush])

    %{state | channel_monitor_ref: Process.monitor(channel)}
  end

  defp connect_or_retry(state) do
    state = retire_connection(state)

    case connect_state(Map.get(state, :connect_opts, []), state) do
      {:ok, connected_state} ->
        connected_state =
          connected_state
          |> Map.put(:last_error, nil)
          |> Map.put(:connect_retry_ref, nil)

        {:noreply, maybe_schedule_initial_sync(connected_state)}

      {:error, reason} when reason in [:invalid_wire_format, :conflicting_transport_version] ->
        {:stop, reason, state}

      {:error, {:missing_config, _path} = reason} ->
        {:stop, reason, state}

      {:error, {:missing_required_config, _fields} = reason} ->
        {:stop, reason, state}

      {:error, reason, failed_state} ->
        Logger.warning("Host agent connect failed; retrying later: #{inspect(reason)}")

        {:noreply,
         failed_state
         |> Map.put(:last_error, reason)
         |> schedule_connect_retry()}

      {:error, reason} ->
        Logger.warning("Host agent connect failed; retrying later: #{inspect(reason)}")
        {:noreply, schedule_connect_retry(%{state | last_error: reason})}
    end
  end

  defp schedule_connect_retry(%{connect_retry_ref: ref} = state) when is_reference(ref), do: state

  defp schedule_connect_retry(state) do
    interval_ms = reconnect_interval_ms(state)
    %{state | connect_retry_ref: :erlang.start_timer(interval_ms, self(), :connect_retry)}
  end

  defp retire_connection(%{owns_connection?: true, channel: channel} = state) do
    monitored? = is_reference(Map.get(state, :channel_monitor_ref))

    if monitored?,
      do: Process.demonitor(state.channel_monitor_ref, [:flush])

    if monitored? and is_pid(channel) and channel != self() and Process.alive?(channel) do
      Channel.retire(channel)
    end

    retire_socket(Map.get(state, :socket))

    state
    |> Map.put(:capabilities, %{})
    |> Map.put(:channel, nil)
    |> Map.put(:socket, nil)
    |> Map.put(:channel_monitor_ref, nil)
  end

  defp retire_connection(state), do: state

  defp retire_unpublished_connection(%{channel: channel} = connection) do
    if is_pid(channel) and channel != self(), do: Channel.retire(channel)
    retire_socket(Map.get(connection, :socket))
  end

  defp retire_socket(socket) when is_pid(socket) and socket != self(),
    do: Channel.retire_socket(socket)

  defp retire_socket(_socket), do: :ok

  defp maybe_schedule_initial_sync(
         %{sync_on_start?: true, channel: channel, config: config} = state
       )
       when not is_nil(channel) and not is_nil(config) do
    schedule_sync(state, 0)
  end

  defp maybe_schedule_initial_sync(state), do: state

  defp schedule_next_sync(state) do
    schedule_sync(state, sync_interval_ms(state.config))
  end

  defp schedule_sync(state, interval_ms) do
    cancel_timer(state.sync_timer_ref)
    %{state | sync_timer_ref: Process.send_after(self(), :sync, interval_ms)}
  end

  defp sync_interval_ms(config) when is_map(config) do
    case Map.get(config, :interval_ms, 60_000) do
      interval_ms when is_integer(interval_ms) and interval_ms > 0 -> interval_ms
      _ -> 60_000
    end
  end

  defp sync_interval_ms(_config), do: 60_000

  defp reconnect_interval_ms(%{last_error: {:handshake_rejected, _}} = state),
    do: max(1_000, configured_retry_ms(state))

  defp reconnect_interval_ms(%{last_error: error} = state)
       when error in [:invalid_protocol_selection, :socket_configuration_mismatch],
       do: max(1_000, configured_retry_ms(state))

  defp reconnect_interval_ms(state), do: configured_retry_ms(state)

  defp configured_retry_ms(state) do
    state
    |> Map.get(:config)
    |> sync_interval_ms()
    |> min(60_000)
  end

  defp set_memory_connection(memory_proxy_module, connection) do
    _ = Code.ensure_loaded(memory_proxy_module)

    if function_exported?(memory_proxy_module, :set_connection, 1) do
      memory_proxy_module.set_connection(connection)
    else
      memory_proxy_module.set_channel(connection.channel)
    end
  end

  defp set_connection_owner(memory_proxy_module) do
    _ = Code.ensure_loaded(memory_proxy_module)

    if function_exported?(memory_proxy_module, :set_connection_owner, 1),
      do: memory_proxy_module.set_connection_owner(self()),
      else: :ok
  end

  defp cancel_timer(ref) when is_reference(ref), do: Process.cancel_timer(ref)
  defp cancel_timer(_ref), do: false

  defp maybe_start_capture(capture_supervisor_module, config, existing_pid)

  defp maybe_start_capture(capture_supervisor_module, config, existing_pid)
       when is_pid(existing_pid) do
    if Process.alive?(existing_pid) do
      {:ok, existing_pid}
    else
      maybe_start_capture(capture_supervisor_module, config, nil)
    end
  end

  defp maybe_start_capture(capture_supervisor_module, %{capture: capture_config} = config, _pid)
       when is_map(capture_config) do
    capture_config =
      capture_config
      |> Map.put(:host_id, field(config, :host_id))
      |> Map.put(:host_label, field(config, :machine_name))

    case capture_supervisor_module.start_link(capture_config) do
      {:ok, pid} -> {:ok, pid}
      :ignore -> {:ok, nil}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {:error, {:capture_start_failed, reason}}
    end
  end

  defp maybe_start_capture(_capture_supervisor_module, _config, _pid), do: {:ok, nil}

  defp maybe_start_memory(config, existing_pid \\ nil)

  defp maybe_start_memory(config, existing_pid) when is_pid(existing_pid) do
    if Process.alive?(existing_pid), do: {:ok, existing_pid}, else: maybe_start_memory(config)
  end

  defp maybe_start_memory(%{memory: %{enabled: true} = memory_config}, _existing_pid) do
    case MemorySupervisor.start_link(memory_config) do
      {:ok, pid} ->
        {:ok, pid}

      :ignore ->
        {:ok, nil}

      {:error, {:already_started, pid}} ->
        {:ok, pid}

      {:error, reason} ->
        {:error, {:memory_start_failed, reason}}
    end
  end

  defp maybe_start_memory(_config, _existing_pid), do: {:ok, nil}

  defp maybe_start_trace(config, existing_pid \\ nil)

  defp maybe_start_trace(config, existing_pid) when is_pid(existing_pid) do
    if Process.alive?(existing_pid), do: {:ok, existing_pid}, else: maybe_start_trace(config)
  end

  defp maybe_start_trace(%{telemetry: %{enabled: true} = telemetry_config}, _existing_pid) do
    case TraceSupervisor.start_link(telemetry_config) do
      {:ok, pid} ->
        configure_trace(telemetry_config)
        {:ok, pid}

      :ignore ->
        {:ok, nil}

      {:error, {:already_started, pid}} ->
        configure_trace(telemetry_config)
        {:ok, pid}

      {:error, reason} ->
        {:error, {:trace_start_failed, reason}}
    end
  end

  defp maybe_start_trace(_config, _existing_pid), do: {:ok, nil}

  defp configure_trace(telemetry_config) do
    Application.put_env(:backplane_host_agent, :telemetry_config, telemetry_config)
  end

  # The router stamps offline-queued records with this host's id.
  defp configure_memory_router(config) do
    memory_config =
      (Map.get(config, :memory) || %{}) |> Map.put(:host_id, field(config, :host_id))

    Application.put_env(:backplane_host_agent, :memory_config, memory_config)

    Application.put_env(
      :backplane_host_agent,
      :memory_store,
      Map.get(memory_config, :store_name, Backplane.HostAgent.Memory.Store)
    )
  end

  defp validate_required_config(config) do
    missing =
      [:host_id, :hub_url, :token, :machine_name]
      |> Enum.filter(fn key ->
        value = field(config, key)

        is_nil(value) or value == "" or
          value in ["REPLACE_WITH_AUTH_TOKEN", "REPLACE_WITH_AGENT_ID"]
      end)

    case missing do
      [] -> :ok
      fields -> {:error, {:missing_required_config, fields}}
    end
  end

  defp maybe_start_http_server(http_server_module, config, existing_pid \\ nil)

  defp maybe_start_http_server(http_server_module, config, existing_pid)
       when is_pid(existing_pid) do
    if Process.alive?(existing_pid) do
      {:ok, existing_pid}
    else
      maybe_start_http_server(http_server_module, config)
    end
  end

  defp maybe_start_http_server(http_server_module, config, _existing_pid) do
    case http_server_module.child_spec(config) do
      nil ->
        {:ok, nil}

      spec ->
        case Supervisor.start_link([spec], strategy: :one_for_one) do
          {:ok, pid} -> {:ok, pid}
          {:error, reason} -> {:error, {:http_server_start_failed, reason}}
        end
    end
  end

  defp maybe_write_sample(config_module, path) do
    if function_exported?(config_module, :write_sample, 1) do
      config_module.write_sample(path)
    end
  end

  defp read_manifest(config) do
    Manifest.read(Map.fetch!(config, :manifest_path), Map.fetch!(config, :machine_name))
  rescue
    error in [File.Error, Formata.Error, ArgumentError] ->
      {:error, {:manifest_read_error, Exception.message(error)}}
  end

  defp execute_actions(actions, state) do
    Enum.map(actions, &execute_action(&1, state))
  end

  defp execute_action(%{action: action, skill: skill} = planned, state)
       when action in [:install, :update, :repair] do
    installer_module = Map.get(state, :installer_module, Installer)

    case installer_module.install(skill, installer_config(state)) do
      {:ok, installed_targets} ->
        result(planned, status_for(action), installed_targets)

      :ok ->
        result(planned, status_for(action), targets(skill))

      {:error, reason} ->
        planned
        |> result(:failed, targets(skill))
        |> Map.put("error", format_error(reason))
    end
  end

  defp execute_action(%{action: :noop, skill: %{"id" => _}} = planned, state) do
    if Map.get(state, :installer_module, Installer) == Installer and
         Installer.repair_needed?(planned.skill, state.config) do
      execute_action(%{planned | action: :repair}, state)
    else
      result(planned, :noop, targets(planned.skill))
    end
  end

  defp execute_action(%{action: :noop} = planned, _state),
    do: result(planned, :noop, targets(planned.skill))

  defp execute_action(%{action: :remove} = planned, state) do
    installer_module = Map.get(state, :installer_module, Installer)

    case installer_module.remove(planned.skill, Map.fetch!(state, :config)) do
      {:ok, removed_targets} ->
        result(planned, :removed, removed_targets)

      :ok ->
        result(planned, :removed, targets(planned.skill))

      {:error, reason} ->
        planned
        |> result(:failed, targets(planned.skill))
        |> Map.put("error", format_error(reason))
    end
  end

  defp finish_run(state, :failed, results) do
    reason =
      results
      |> Enum.find_value(fn result -> if result["status"] == "failed", do: result["error"] end)
      |> Kernel.||(:sync_failed)

    fail_run(state, reason)
  end

  defp finish_run(state, _status, _results) do
    {:ok, Map.merge(state, %{last_sync: DateTime.utc_now(), last_error: nil})}
  end

  defp fail_run(%{owns_connection?: true} = state, reason)
       when reason == :not_connected or channel_exit_reason(reason) do
    state =
      state
      |> retire_connection()
      |> Map.put(:last_error, reason)
      |> schedule_connect_retry()

    {:error, reason, state}
  end

  defp fail_run(state, reason) do
    {:error, reason, Map.put(state, :last_error, reason)}
  end

  defp push(channel_module, channel, event, payload) do
    case channel_module.push(channel, event, payload) do
      {:ok, reply} -> {:ok, reply}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_reply, other}}
    end
  catch
    :exit, reason -> {:error, {:channel_exit, reason}}
  end

  defp skills(%{"skills" => skills}) when is_list(skills), do: skills
  defp skills(%{skills: skills}) when is_list(skills), do: skills
  defp skills(_desired_state), do: []

  defp status_for(:install), do: :installed
  defp status_for(:update), do: :updated
  defp status_for(:repair), do: :repaired

  defp sync_status(results) do
    if Enum.any?(results, &(&1["status"] == "failed")) do
      :failed
    else
      :synced
    end
  end

  defp result(planned, status, installed_targets) do
    skill = planned.skill

    %{
      "checksum" => field(skill, :checksum),
      "desired_checksum" => field(skill, :checksum),
      "desired_version" => field(skill, :version),
      "installed_checksum" => installed_checksum(status, skill),
      "installed_version" => installed_version(status, skill),
      "skill_id" => field(skill, :id),
      "skill_name" => field(skill, :name, planned.slug),
      "skill_slug" => planned.slug,
      "status" => to_string(status),
      "targets" => installed_targets
    }
  end

  defp installed_checksum(:failed, _skill), do: nil
  defp installed_checksum(_status, skill), do: field(skill, :checksum)

  defp installed_version(:failed, _skill), do: nil
  defp installed_version(_status, skill), do: field(skill, :version)

  defp targets(skill), do: field(skill, :targets, [])

  defp installer_config(state) do
    state
    |> Map.fetch!(:config)
    |> Map.put(:channel, Map.get(state, :channel))
    |> Map.put(
      :skill_bundle_protocol,
      Map.get(Map.get(state, :capabilities, %{}), :skill_bundle, "skill_bundle.v1")
    )
    |> Map.put(:channel_module, Map.get(state, :channel_module, Channel))
  end

  defp field(map, key, default \\ nil) do
    Map.get(map, key, Map.get(map, Atom.to_string(key), default))
  end

  defp maybe_write_manifest(config, manifest, actions, results, _status) do
    next_manifest = apply_manifest_actions(manifest, actions, results)

    Manifest.write(Map.fetch!(config, :manifest_path), next_manifest)
    :ok
  rescue
    error in File.Error ->
      {:error, {:file_error, error.reason}}

    error in [ArgumentError, Protocol.UndefinedError, ErlangError] ->
      {:error, {:manifest_encode_error, Exception.message(error)}}
  end

  defp apply_manifest_actions(manifest, actions, results) do
    now = DateTime.utc_now() |> DateTime.to_iso8601()
    result_by_slug = Map.new(results, fn result -> {result["skill_slug"], result} end)

    skills =
      Enum.reduce(actions, manifest.skills, fn action, skills ->
        result = Map.get(result_by_slug, action.slug)

        if result && result["status"] == "failed" do
          skills
        else
          apply_manifest_action(skills, action, result, now)
        end
      end)

    %{manifest | skills: skills}
  end

  defp apply_manifest_action(skills, %{action: :remove, slug: slug}, result, _now) do
    removed_targets = field(result || %{}, :targets, [])

    case Enum.find(skills, &(field(&1, :slug) == slug)) do
      nil ->
        skills

      existing ->
        remaining_targets = targets(existing) -- removed_targets
        other_skills = Enum.reject(skills, &(field(&1, :slug) == slug))

        if remaining_targets == [] do
          other_skills
        else
          [Map.put(existing, :targets, remaining_targets) | other_skills]
        end
    end
  end

  defp apply_manifest_action(skills, %{action: :noop} = action, result, now) do
    if result && result["status"] == "repaired" do
      apply_manifest_action(skills, %{action | action: :repair}, result, now)
    else
      case field(action.skill, :target_paths) do
        paths when is_map(paths) ->
          Enum.map(skills, fn skill ->
            if field(skill, :slug) == action.slug,
              do: Map.put(skill, :target_paths, paths),
              else: skill
          end)

        _ ->
          skills
      end
    end
  end

  defp apply_manifest_action(skills, %{action: action, skill: skill, slug: slug}, result, now)
       when action in [:install, :update, :repair] do
    entry = manifest_entry(skill, result, now)

    [entry | Enum.reject(skills, &(field(&1, :slug) == slug))]
  end

  defp manifest_entry(skill, result, installed_at) do
    installed = field(result || %{}, :targets, targets(skill))

    %{
      name: field(skill, :name),
      slug: field(skill, :slug),
      version: field(skill, :version),
      checksum: field(skill, :checksum),
      targets: installed,
      target_paths: Map.take(field(skill, :target_paths, %{}), installed),
      owned: true,
      installed_at: installed_at
    }
  end

  defp format_error({:local_skill_conflict, _path}), do: "local_skill_conflict"
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_error(reason), do: inspect(reason)
end
