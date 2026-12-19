defmodule Backplane.HostAgent.WorkerTest do
  use ExUnit.Case, async: false

  alias Backplane.HostAgent.{AgentChannel, Config, ConfiguredMCP, Installer, Manifest, Worker}

  defmodule FakeChannel do
    def push(_channel, event, payload) do
      owner = Process.get(:test_owner) || :persistent_term.get({__MODULE__, :owner}, self())
      send(owner, {:push, event, payload})

      case Process.get({__MODULE__, event}) do
        nil -> {:ok, %{"ok" => true}}
        reply when is_function(reply, 0) -> reply.()
        reply -> reply
      end
    end
  end

  defmodule ExitingChannel do
    def push(_channel, event, payload) do
      owner = Process.get(:test_owner) || :persistent_term.get({__MODULE__, :owner}, self())
      send(owner, {:push, event, payload})
      exit(:shutdown)
    end
  end

  defmodule RaisingChannel do
    def push(_channel, _event, _payload) do
      raise KeyError,
        key: :missing,
        term: %{headers: %{authorization: "nested-exception-fixture-token"}}
    end
  end

  defmodule FakeInstaller do
    def install(skill, config) do
      send(self(), {:install, skill, config})
      Process.get(__MODULE__, {:ok, ["agents"]})
    end

    def remove(skill, config) do
      send(self(), {:remove, skill, config})
      Process.get({__MODULE__, :remove}, {:ok, ["agents"]})
    end
  end

  defmodule FakeRuntimeConfig do
    def load_default do
      {:ok,
       %{
         host_id: "host-1",
         hub_url: "http://localhost:4220",
         machine_name: "t430",
         manifest_path: "/tmp/manifest.json",
         token: "host-token"
       }}
    end
  end

  defmodule StructRuntimeConfig do
    def load_default do
      {:ok, config} = FakeRuntimeConfig.load_default()

      {:ok,
       struct!(
         Config,
         Map.put(config, :memory, %{
           host_sync: %{enabled: true, development_plaintext: true, sync_interval_ms: 1_000}
         })
       )}
    end
  end

  defmodule FastRuntimeConfig do
    def load_default do
      {:ok,
       %{
         host_id: "host-1",
         hub_url: "http://localhost:4220",
         interval_ms: 10,
         machine_name: "t430",
         manifest_path: "/tmp/manifest.json",
         token: "host-token"
       }}
    end
  end

  defmodule ReconnectRuntimeConfig do
    def load_default do
      {:ok,
       %{
         host_id: "host-1",
         hub_url: "http://localhost:4220",
         interval_ms: 60_000,
         machine_name: "t430",
         manifest_path: "/tmp/manifest.json",
         memory: %{enabled: true},
         token: "host-token"
       }}
    end
  end

  defmodule OfflineRuntimeConfig do
    def load_default do
      {:ok,
       %{
         host_id: "host-authoritative",
         hub_url: "http://localhost:4220",
         interval_ms: 60_000,
         machine_name: "t430",
         manifest_path: "/tmp/manifest.json",
         memory: %{enabled: false},
         capture: %{enabled: true, host_id: "spoofed", db_path: "/tmp/capture.db"},
         telemetry: %{enabled: false},
         http_bind: "127.0.0.1",
         http_port: 4222,
         token: "host-token"
       }}
    end
  end

  defmodule FakeConnector do
    def connect(config) do
      owner = :persistent_term.get({__MODULE__, :owner})
      send(owner, {:connect, config})

      :persistent_term.get(
        {__MODULE__, :connection},
        {:ok,
         %{channel: self(), host_id: "host-1", host_name: "t430", socket: self(), memory: %{}}}
      )
    end
  end

  defmodule FailingConnector do
    def connect(config) do
      owner = :persistent_term.get({__MODULE__, :owner})
      send(owner, {:connect_failed, config})
      {:error, :hub_down}
    end
  end

  defmodule RejectingMemoryProxy do
    def set_connection(_connection), do: {:error, :fixture_install_failed}
  end

  defmodule FakeMemoryProxy do
    def set_connection_owner(owner_pid) do
      owner = :persistent_term.get({__MODULE__, :owner})
      send(owner, {:set_connection_owner, owner_pid})
      :ok
    end

    def set_channel(channel) do
      owner = :persistent_term.get({__MODULE__, :owner})
      send(owner, {:set_channel, channel})
      :ok
    end
  end

  defmodule FakeCaptureSupervisor do
    def start_link(config) do
      owner = :persistent_term.get({__MODULE__, :owner})
      send(owner, {:capture_start, config})
      {:ok, spawn_link(fn -> Process.sleep(:infinity) end)}
    end
  end

  defmodule FailingCaptureSupervisor do
    def start_link(config) do
      owner = :persistent_term.get({__MODULE__, :owner})
      send(owner, {:capture_start_failed, config})
      {:error, :spool_unavailable}
    end
  end

  defmodule FakeHttpServer do
    def child_spec(_config), do: nil
  end

  defmodule CountingHttpServer do
    def child_spec(config) do
      owner = :persistent_term.get({__MODULE__, :owner})
      send(owner, {:http_child_spec_called, config})
      nil
    end
  end

  defmodule LiveHttpServer do
    def child_spec(config) do
      owner = :persistent_term.get({__MODULE__, :owner})
      send(owner, {:http_child_spec_called, config})

      Task.child_spec(fn ->
        send(owner, {:http_child_started, self()})
        Process.sleep(:infinity)
      end)
    end
  end

  defmodule ConfigObservingHttpServer do
    def child_spec(config) do
      owner = :persistent_term.get({__MODULE__, :owner})

      send(owner, {
        :http_memory_config,
        Application.get_env(:backplane_host_agent, :memory_config),
        Application.get_env(:backplane_host_agent, :memory_store)
      })

      Task.child_spec(fn ->
        send(owner, {:http_ready, self(), config.host_id})
        Process.sleep(:infinity)
      end)
    end
  end

  test "OTP status and crash diagnostics omit config and connection secrets" do
    secret = "status-fixture-sensitive-token"
    config = %Config{token: secret, memory: %{enabled: false}}

    {:ok, worker} =
      Worker.start_link(name: nil, connect?: false, config: config, sync_on_start?: false)

    Process.unlink(worker)
    on_exit(fn -> if Process.alive?(worker), do: GenServer.stop(worker) end)
    ref = Process.monitor(worker)
    refute inspect(:sys.get_status(worker)) =~ secret

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(worker, {:unsupported_message, config, %{authorization: secret}})
        assert_receive {:DOWN, ^ref, :process, ^worker, _reason}
      end)

    refute log =~ secret
    refute log =~ "connect_opts"
    refute log =~ "host_id"
    assert log =~ "FunctionClauseError"
  end

  test "callback failures retain exception type and locations without nested payloads" do
    {:ok, worker} =
      Worker.start_link(
        name: nil,
        connect?: false,
        config: %Config{token: "callback-config-fixture-token"},
        channel: self(),
        channel_module: RaisingChannel,
        sync_on_start?: false
      )

    Process.unlink(worker)
    on_exit(fn -> if Process.alive?(worker), do: GenServer.stop(worker) end)
    ref = Process.monitor(worker)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(worker, :sync)
        assert_receive {:DOWN, ^ref, :process, ^worker, {%KeyError{term: nil}, stacktrace}}
        assert {RaisingChannel, :push, 3, location} = hd(stacktrace)
        assert is_integer(location[:line])
        assert location[:file]

        assert Enum.all?(stacktrace, fn {_module, _function, arity, _location} ->
                 is_integer(arity)
               end)
      end)

    refute log =~ "nested-exception-fixture-token"
    refute log =~ "callback-config-fixture-token"
    refute log =~ "connect_opts"
    assert log =~ "KeyError"
    assert log =~ "RaisingChannel.push/3"
  end

  test "status returns last sync state" do
    {:ok, pid} = Worker.start_link(name: nil, connect?: false)

    assert %{last_sync: nil, last_error: nil} = GenServer.call(pid, :status)
  end

  test "loads config and connects when started by the release supervisor" do
    :persistent_term.put({FakeConnector, :owner}, self())
    :persistent_term.put({FakeMemoryProxy, :owner}, self())

    on_exit(fn ->
      :persistent_term.erase({FakeConnector, :owner})
      :persistent_term.erase({FakeMemoryProxy, :owner})
    end)

    {:ok, pid} =
      Worker.start_link(
        name: nil,
        config_module: FakeRuntimeConfig,
        connector_module: FakeConnector,
        http_server_module: FakeHttpServer,
        memory_proxy_module: FakeMemoryProxy,
        sync_on_start?: false
      )

    assert_receive {:connect, %{host_id: "host-1", machine_name: "t430", token: "host-token"}}
    assert_receive {:set_channel, ^pid}

    assert %{channel: ^pid, config: %{machine_name: "t430"}, last_error: nil} =
             GenServer.call(pid, :status)
  end

  @tag :tmp_dir
  test "an unusable history config does not interrupt the host connection or expose settings", %{
    tmp_dir: dir
  } do
    :persistent_term.put({FakeConnector, :owner}, self())
    :persistent_term.put({FakeMemoryProxy, :owner}, self())

    on_exit(fn ->
      :persistent_term.erase({FakeConnector, :owner})
      :persistent_term.erase({FakeMemoryProxy, :owner})
    end)

    {:ok, base} = FakeRuntimeConfig.load_default()

    settings = %{
      enabled: true,
      sync: true,
      account: "private-fixture",
      exclude_commands: ["sensitive-fixture"]
    }

    config =
      Map.merge(base, %{
        work_dir: dir,
        socket_url: "ws://outside.invalid/socket",
        shell_history: settings
      })

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        pid =
          start_supervised!(
            {Worker,
             name: nil,
             connect?: true,
             config: config,
             connector_module: FakeConnector,
             http_server_module: FakeHttpServer,
             memory_proxy_module: FakeMemoryProxy,
             sync_on_start?: false}
          )

        assert_receive {:set_channel, ^pid}, 2_000

        assert %{channel: ^pid, history_runtime: nil, last_error: nil} =
                 GenServer.call(pid, :status)

        refute File.exists?(Path.join(dir, "shell_history"))
      end)

    assert log =~ "Shell history unavailable"
    refute log =~ "sensitive-fixture"

    refute inspect(Worker.format_status(%{state: %{history_runtime: {settings, self()}}})) =~
             "private-fixture"

    refute inspect(%Config{shell_history: settings}) =~ "sensitive-fixture"
  end

  test "reports when local settings were applied" do
    :persistent_term.put({FakeConnector, :owner}, self())
    :persistent_term.put({FakeMemoryProxy, :owner}, self())

    :persistent_term.put(
      {FakeConnector, :connection},
      {:ok,
       %{
         channel: start_supervised!({Agent, fn -> nil end}, id: make_ref())
       }}
    )

    on_exit(fn ->
      :persistent_term.erase({FakeConnector, :owner})
      :persistent_term.erase({FakeConnector, :connection})
      :persistent_term.erase({FakeMemoryProxy, :owner})
    end)

    {:ok, pid} =
      Worker.start_link(
        name: nil,
        config_module: FakeRuntimeConfig,
        connector_module: FakeConnector,
        http_server_module: FakeHttpServer,
        memory_proxy_module: FakeMemoryProxy,
        sync_on_start?: false
      )

    state = GenServer.call(pid, :status)
    assert {:ok, _, _} = DateTime.from_iso8601(state.local_settings_applied_at)
    refute Map.has_key?(state, :memory_negotiation_report)

    assert state.local_settings_applied_at ==
             GenServer.call(pid, :status).local_settings_applied_at

    GenServer.stop(pid)
  end

  test "survives startup connect failure and retries" do
    :persistent_term.put({FailingConnector, :owner}, self())

    on_exit(fn ->
      :persistent_term.erase({FailingConnector, :owner})
    end)

    {:ok, pid} =
      Worker.start_link(
        name: nil,
        config_module: FastRuntimeConfig,
        connector_module: FailingConnector,
        http_server_module: FakeHttpServer,
        sync_on_start?: false
      )

    assert_receive {:connect_failed, %{host_id: "host-1", interval_ms: 10}}
    assert Process.alive?(pid)

    assert %{channel: nil, last_error: :hub_down, connect_retry_ref: retry_ref} =
             GenServer.call(pid, :status)

    assert is_reference(retry_ref)
    assert_receive {:connect_failed, %{host_id: "host-1", interval_ms: 10}}, 100
  end

  test "explicit standalone config prepares HTTP before connecting and survives host-first retry" do
    owners = [FakeConnector, FakeMemoryProxy, FakeCaptureSupervisor, ConfigObservingHttpServer]
    Enum.each(owners, &:persistent_term.put({&1, :owner}, self()))
    :persistent_term.put({FakeConnector, :connection}, {:error, :hub_down})

    env_keys = [:memory_config, :memory_store]
    previous_env = Map.new(env_keys, &{&1, Application.fetch_env(:backplane_host_agent, &1)})

    {:ok, config} = OfflineRuntimeConfig.load_default()

    memory_config = %{
      enabled: true,
      bound_scope: "standalone_scope",
      store_name: :standalone_startup_store,
      host_sync: %{enabled: true, development_plaintext: true}
    }

    config = struct!(Config, Map.put(config, :memory, memory_config))
    memory_supervisor = alive_pid()

    on_exit(fn ->
      Enum.each(owners, &:persistent_term.erase({&1, :owner}))
      :persistent_term.erase({FakeConnector, :connection})
      stop_pid(memory_supervisor)

      Enum.each(previous_env, fn
        {key, {:ok, value}} -> Application.put_env(:backplane_host_agent, key, value)
        {key, :error} -> Application.delete_env(:backplane_host_agent, key)
      end)
    end)

    {:ok, worker} =
      Worker.start_link(
        name: nil,
        connect?: true,
        config: config,
        config_module: FakeRuntimeConfig,
        connector_module: FakeConnector,
        capture_supervisor_module: FakeCaptureSupervisor,
        http_server_module: ConfigObservingHttpServer,
        memory_proxy_module: FakeMemoryProxy,
        memory_supervisor: memory_supervisor,
        sync_on_start?: false
      )

    assert_receive {:set_connection_owner, ^worker}
    assert_receive {:capture_start, %{host_id: "host-authoritative", host_label: "t430"}}
    expected_memory_config = Map.put(memory_config, :host_id, "host-authoritative")
    assert_receive {:http_memory_config, ^expected_memory_config, :standalone_startup_store}

    assert_receive {:http_ready, http_child, "host-authoritative"}
    assert_receive {:connect, ^config}

    assert %{
             channel: nil,
             config: ^config,
             owns_connection?: true,
             memory_supervisor: ^memory_supervisor,
             capture_supervisor: capture_supervisor,
             http_supervisor: http_supervisor,
             connect_retry_ref: retry_ref,
             last_error: :hub_down
           } = GenServer.call(worker, :status)

    assert is_reference(retry_ref)
    assert Process.alive?(http_child)

    :persistent_term.put(
      {FakeConnector, :connection},
      {:ok,
       %{
         channel: start_supervised!({Agent, fn -> nil end}, id: make_ref()),
         host_id: config.host_id,
         host_name: config.machine_name,
         socket: socket_supervisor(:offline_reconnect_socket)
       }}
    )

    send(worker, :connect_retry)
    assert_receive {:connect, ^config}

    assert %{
             memory_supervisor: ^memory_supervisor,
             capture_supervisor: ^capture_supervisor,
             http_supervisor: ^http_supervisor,
             last_error: nil
           } = GenServer.call(worker, :status)

    GenServer.stop(worker)

    refute_receive {:capture_start, _}, 50
    refute_receive {:http_memory_config, _, _}, 50
  end

  test "late asynchronous channel replies cannot crash the connection owner" do
    {:ok, state} = Worker.init(connect?: false, sync_on_start?: false)
    message = %Phoenix.SocketClient.Message{event: "phx_reply", payload: %{}, ref: "late"}
    assert {:noreply, ^state} = Worker.handle_info(message, state)
  end

  test "the complete joined connection is retired if connection installation fails" do
    channel = start_supervised!({Agent, fn -> nil end})
    socket = socket_supervisor(:unpublished_socket)
    :persistent_term.put({FakeConnector, :owner}, self())
    :persistent_term.put({FakeConnector, :connection}, {:ok, %{channel: channel, socket: socket}})

    on_exit(fn ->
      :persistent_term.erase({FakeConnector, :owner})
      :persistent_term.erase({FakeConnector, :connection})
    end)

    worker =
      start_supervised!(
        {Worker,
         name: nil,
         connect?: true,
         config_module: FakeRuntimeConfig,
         connector_module: FakeConnector,
         http_server_module: FakeHttpServer,
         memory_proxy_module: RejectingMemoryProxy,
         sync_on_start?: false}
      )

    assert_receive {:connect, _}
    assert %{channel: nil, last_error: :fixture_install_failed} = GenServer.call(worker, :status)
    refute Process.alive?(channel)
    refute Process.alive?(socket)
  end

  test "obsolete retry timers cannot replace a newer connection" do
    {:ok, state} = Worker.init(connect?: false, sync_on_start?: false, channel: self())

    assert {:noreply, ^state} =
             Worker.handle_info({:timeout, make_ref(), :connect_retry}, state)
  end

  test "a failed owned connection is retired once and obsolete loss notifications are ignored" do
    channel = start_supervised!({Agent, fn -> nil end})
    socket = socket_supervisor(:lost_socket)
    ref = Process.monitor(channel)

    {:ok, state} =
      Worker.init(
        connect?: false,
        sync_on_start?: false,
        owns_connection?: true,
        channel: channel,
        socket: socket
      )

    state = %{state | channel_monitor_ref: ref}
    assert {:noreply, next} = Worker.handle_info({:memory_connection_lost, channel}, state)
    refute Process.alive?(channel)
    refute Process.alive?(socket)
    assert next.channel == nil
    assert next.socket == nil
    assert next.channel_monitor_ref == nil
    assert is_reference(next.connect_retry_ref)
    assert {:noreply, ^next} = Worker.handle_info({:memory_connection_lost, channel}, next)
    Process.cancel_timer(next.connect_retry_ref)
  end

  test "a channel DOWN retires its socket before scheduling a fresh connection" do
    channel = start_supervised!({Agent, fn -> nil end})
    socket = socket_supervisor(:down_socket)
    ref = Process.monitor(channel)

    {:ok, state} =
      Worker.init(
        connect?: false,
        sync_on_start?: false,
        owns_connection?: true,
        channel: channel,
        socket: socket
      )

    state = %{state | channel_monitor_ref: ref}
    Agent.stop(channel)
    assert_receive {:DOWN, ^ref, :process, ^channel, :normal} = down
    assert {:noreply, next} = Worker.handle_info(down, state)
    refute Process.alive?(socket)
    assert next.channel == nil
    assert next.socket == nil
    assert is_reference(next.connect_retry_ref)
    Process.cancel_timer(next.connect_retry_ref)
  end

  test "worker termination preserves borrowed connections and self fixtures" do
    channel = start_supervised!({Agent, fn -> nil end})
    socket = socket_supervisor(:borrowed_socket)

    {:ok, borrowed} =
      Worker.init(connect?: false, sync_on_start?: false, channel: channel, socket: socket)

    assert :ok = Worker.terminate(:normal, borrowed)
    assert Process.alive?(channel)
    assert Process.alive?(socket)

    {:ok, owned} =
      Worker.init(
        connect?: false,
        sync_on_start?: false,
        owns_connection?: true,
        channel: self(),
        socket: self()
      )

    assert :ok = Worker.terminate(:normal, owned)
  end

  test "server channel failure automatically reconnects shared providers" do
    alias Backplane.HostAgent.{AgentChannel, MemoryProxy}
    start_supervised!({Registry, keys: :unique, name: __MODULE__.ReconnectRegistry})
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    args = {nil, nil, "host_agent:reconnect-fixture", %{}, __MODULE__.ReconnectRegistry}
    {:ok, first} = DynamicSupervisor.start_child(supervisor, {AgentChannel, args})
    first_socket = socket_supervisor(:first_socket)
    second_socket = socket_supervisor(:second_socket)
    {:ok, config} = StructRuntimeConfig.load_default()
    config = %{config | interval_ms: 20}

    connection = %{
      channel: first,
      host_id: "host-1",
      socket: first_socket,
      wire_format: "etf_v1",
      capabilities: %{host_api: "host_api.v2", skill_bundle: "skill_bundle.v2"}
    }

    :persistent_term.put({FakeConnector, :owner}, self())
    :persistent_term.put({FakeConnector, :connection}, {:ok, connection})

    on_exit(fn ->
      :persistent_term.erase({FakeConnector, :owner})
      :persistent_term.erase({FakeConnector, :connection})
      MemoryProxy.set_channel(nil)
    end)

    worker =
      start_supervised!(
        {Worker,
         name: nil,
         connect?: true,
         config: config,
         connector_module: FakeConnector,
         http_server_module: FakeHttpServer,
         sync_on_start?: false}
      )

    assert_receive {:connect, _}

    assert %{socket: ^first_socket, channel_monitor_ref: old_ref} =
             GenServer.call(worker, :status)

    assert MemoryProxy.wire_context(first) == {"etf_v1", "host_agent:host-1"}
    assert MemoryProxy.channel() == first

    # Prepare the next authenticated channel before notifying the first of its
    # server-side closure; no direct connect_retry message drives this recovery.
    next_args = {nil, nil, "host_agent:reconnect-next", %{}, __MODULE__.ReconnectRegistry}
    {:ok, second} = DynamicSupervisor.start_child(supervisor, {AgentChannel, next_args})

    :persistent_term.put(
      {FakeConnector, :connection},
      {:ok,
       %{
         connection
         | channel: second,
           socket: second_socket,
           wire_format: "json_v2",
           capabilities: %{host_api: "host_api.v1", skill_bundle: "skill_bundle.v1"}
       }}
    )

    send(first, %Phoenix.SocketClient.Message{event: "phx_error", payload: %{}})
    assert_receive {:connect, _}, 1_000
    send(worker, {:socket_client_push_error, first, "api_response", :message_too_large})

    assert %{channel: ^second, capabilities: %{host_api: "host_api.v1"}, last_error: nil} =
             GenServer.call(worker, :status)

    assert MemoryProxy.wire_context(first) == {"json_v2", nil}
    assert MemoryProxy.wire_context(second) == {"json_v2", "host_agent:host-1"}
    assert MemoryProxy.channel() == second
    refute Process.alive?(first_socket)
    assert Process.alive?(second_socket)
    assert DynamicSupervisor.count_children(supervisor).active == 1
    send(worker, {:DOWN, old_ref, :process, first, :normal})
    assert %{channel: ^second} = GenServer.call(worker, :status)
    refute_receive {:connect, _}, 50

    GenServer.stop(worker)
    refute Process.alive?(second)
    refute Process.alive?(second_socket)
    assert MemoryProxy.channel() == nil
  end

  test "disabled memory ignores an unsolicited memory selection" do
    :persistent_term.put({FakeConnector, :owner}, self())
    :persistent_term.put({FakeMemoryProxy, :owner}, self())
    channel = start_supervised!({Agent, fn -> nil end})

    :persistent_term.put(
      {FakeConnector, :connection},
      {:ok,
       %{
         channel: channel,
         host_id: "host-1",
         memory: %{"selected" => "host_memory.v2", "partitions" => []}
       }}
    )

    on_exit(fn ->
      :persistent_term.erase({FakeConnector, :owner})
      :persistent_term.erase({FakeConnector, :connection})
      :persistent_term.erase({FakeMemoryProxy, :owner})
    end)

    {:ok, config} = StructRuntimeConfig.load_default()
    config = %{config | memory: Map.put(config.memory, :enabled, false)}

    worker =
      start_supervised!(
        {Worker,
         name: nil,
         connect?: true,
         config: config,
         connector_module: FakeConnector,
         http_server_module: FakeHttpServer,
         memory_proxy_module: FakeMemoryProxy,
         sync_on_start?: false}
      )

    assert_receive {:connect, _}

    assert %{channel: ^channel, memory_supervisor: nil} = state = GenServer.call(worker, :status)

    report = Backplane.HostAgent.Reporter.config_report(config, state)
    assert report["memory"]["enabled"] == false
    refute Map.has_key?(report, "memory_negotiation")
    assert Process.alive?(channel)
  end

  test "starts and retains capture and HTTP while the hub remains offline" do
    owners = [FailingConnector, FakeMemoryProxy, FakeCaptureSupervisor, LiveHttpServer]
    Enum.each(owners, &:persistent_term.put({&1, :owner}, self()))

    on_exit(fn -> Enum.each(owners, &:persistent_term.erase({&1, :owner})) end)

    {:ok, worker} =
      Worker.start_link(
        name: nil,
        config_module: OfflineRuntimeConfig,
        connector_module: FailingConnector,
        capture_supervisor_module: FakeCaptureSupervisor,
        http_server_module: LiveHttpServer,
        memory_proxy_module: FakeMemoryProxy,
        sync_on_start?: false
      )

    assert_receive first_message
    assert {:set_connection_owner, ^worker} = first_message

    assert_receive second_message

    assert {:capture_start,
            %{enabled: true, host_id: "host-authoritative", db_path: "/tmp/capture.db"}} =
             second_message

    assert_receive third_message
    assert {:http_child_spec_called, %{host_id: "host-authoritative"}} = third_message
    assert_receive {:connect_failed, %{host_id: "host-authoritative"}}
    assert_receive {:http_child_started, http_child}

    assert %{
             capture_supervisor: capture_supervisor,
             http_supervisor: http_supervisor,
             config: %{host_id: "host-authoritative"},
             last_error: :hub_down
           } = GenServer.call(worker, :status)

    assert Process.alive?(capture_supervisor)
    assert Process.alive?(http_supervisor)
    assert Process.alive?(http_child)

    send(worker, :connect_retry)

    assert_receive {:connect_failed, %{host_id: "host-authoritative"}}
    refute_receive {:capture_start, _}, 50
    refute_receive {:http_child_spec_called, _}, 50

    assert %{
             capture_supervisor: ^capture_supervisor,
             http_supervisor: ^http_supervisor
           } = GenServer.call(worker, :status)
  end

  test "reconnect success reuses the capture supervisor started while offline" do
    owners = [FakeConnector, FakeMemoryProxy, FakeCaptureSupervisor, FakeHttpServer]
    Enum.each(owners, &:persistent_term.put({&1, :owner}, self()))

    on_exit(fn -> Enum.each(owners, &:persistent_term.erase({&1, :owner})) end)

    {:ok, worker} =
      Worker.start_link(
        name: nil,
        connect?: false,
        config_module: OfflineRuntimeConfig,
        connector_module: FakeConnector,
        capture_supervisor_module: FakeCaptureSupervisor,
        http_server_module: FakeHttpServer,
        memory_proxy_module: FakeMemoryProxy,
        sync_on_start?: false
      )

    send(worker, :connect_retry)

    assert_receive {:capture_start, %{host_id: "host-authoritative", host_label: "t430"}}
    assert_receive {:connect, %{host_id: "host-authoritative"}}

    assert %{capture_supervisor: capture_supervisor, channel: ^worker} =
             GenServer.call(worker, :status)

    send(worker, :connect_retry)
    assert_receive {:connect, %{host_id: "host-authoritative"}}
    refute_receive {:capture_start, _}, 50

    assert %{capture_supervisor: ^capture_supervisor, channel: ^worker} =
             GenServer.call(worker, :status)
  end

  test "classifies capture startup failures without attempting a connection" do
    owners = [FailingConnector, FakeMemoryProxy, FailingCaptureSupervisor]
    Enum.each(owners, &:persistent_term.put({&1, :owner}, self()))

    on_exit(fn -> Enum.each(owners, &:persistent_term.erase({&1, :owner})) end)

    {:ok, worker} =
      Worker.start_link(
        name: nil,
        config_module: OfflineRuntimeConfig,
        connector_module: FailingConnector,
        capture_supervisor_module: FailingCaptureSupervisor,
        http_server_module: FakeHttpServer,
        memory_proxy_module: FakeMemoryProxy,
        sync_on_start?: false
      )

    assert_receive {:capture_start_failed, %{host_id: "host-authoritative"}}
    refute_receive {:connect_failed, _}, 50

    assert %{last_error: {:capture_start_failed, :spool_unavailable}} =
             GenServer.call(worker, :status)
  end

  test "reconnect reuses alive side supervisors" do
    :persistent_term.put({FakeConnector, :owner}, self())
    :persistent_term.put({FakeMemoryProxy, :owner}, self())
    :persistent_term.put({CountingHttpServer, :owner}, self())

    memory_supervisor = alive_pid()
    http_supervisor = alive_pid()

    on_exit(fn ->
      :persistent_term.erase({FakeConnector, :owner})
      :persistent_term.erase({FakeMemoryProxy, :owner})
      :persistent_term.erase({CountingHttpServer, :owner})
      stop_pid(memory_supervisor)
      stop_pid(http_supervisor)
    end)

    {:ok, pid} =
      Worker.start_link(
        name: nil,
        connect?: false,
        config_module: ReconnectRuntimeConfig,
        connector_module: FakeConnector,
        http_server_module: CountingHttpServer,
        memory_proxy_module: FakeMemoryProxy,
        memory_supervisor: memory_supervisor,
        http_supervisor: http_supervisor,
        owns_connection?: true,
        sync_on_start?: false
      )

    send(pid, :connect_retry)

    assert_receive {:connect, %{memory: %{enabled: true}}}
    assert_receive {:set_channel, ^pid}
    refute_receive {:http_child_spec_called, _config}, 50

    assert %{
             channel: ^pid,
             memory_supervisor: ^memory_supervisor,
             http_supervisor: ^http_supervisor,
             last_error: nil
           } = GenServer.call(pid, :status)
  end

  @tag :tmp_dir
  test "reconnect replaces the existing sync timer instead of leaving it pending", %{
    tmp_dir: tmp_dir
  } do
    config =
      config(tmp_dir)
      |> Map.put(:interval_ms, 60_000)
      |> put_in([:memory, :enabled], false)
      |> put_in([:telemetry, :enabled], false)

    :persistent_term.put({FakeChannel, :owner}, self())
    :persistent_term.put({FakeConnector, :owner}, self())
    :persistent_term.put({FakeMemoryProxy, :owner}, self())

    on_exit(fn ->
      :persistent_term.erase({FakeChannel, :owner})
      :persistent_term.erase({FakeConnector, :owner})
      :persistent_term.erase({FakeMemoryProxy, :owner})
    end)

    {:ok, pid} =
      Worker.start_link(
        name: nil,
        connect?: false,
        channel: self(),
        channel_module: FakeChannel,
        config: config,
        config_module: FakeRuntimeConfig,
        connector_module: FakeConnector,
        http_server_module: FakeHttpServer,
        memory_proxy_module: FakeMemoryProxy,
        desired: %{"skills" => []},
        installer_module: FakeInstaller,
        owns_connection?: true
      )

    assert_receive {:push, "heartbeat", %{"machine_name" => "t430"}}
    assert_receive {:push, "sync_result", %{"status" => "synced"}}

    assert %{sync_timer_ref: old_timer_ref} = GenServer.call(pid, :status)
    assert is_reference(old_timer_ref)

    send(pid, :connect_retry)

    assert_receive {:connect, %{host_id: "host-1"}}
    assert_receive {:set_channel, ^pid}

    assert %{sync_timer_ref: new_timer_ref} = GenServer.call(pid, :status)
    assert is_reference(new_timer_ref)
    assert new_timer_ref != old_timer_ref
    assert Process.cancel_timer(old_timer_ref) == false
  end

  @tag :tmp_dir
  test "schedules an immediate sync after startup", %{tmp_dir: tmp_dir} do
    config = config(tmp_dir)
    :persistent_term.put({FakeChannel, :owner}, self())

    on_exit(fn ->
      :persistent_term.erase({FakeChannel, :owner})
    end)

    {:ok, pid} =
      Worker.start_link(
        name: nil,
        connect?: false,
        channel: self(),
        channel_module: FakeChannel,
        config: Map.put(config, :interval_ms, 60_000),
        desired: %{"skills" => []},
        installer_module: FakeInstaller
      )

    assert_receive {:push, "heartbeat", %{"machine_name" => "t430"}}
    assert_receive {:push, "sync_result", %{"status" => "synced", "results" => []}}

    assert %{last_sync: %DateTime{}, last_error: nil, sync_timer_ref: timer_ref} =
             GenServer.call(pid, :status)

    assert is_reference(timer_ref)
  end

  @tag :tmp_dir
  test "run_once uses injected desired state and installs planned skills", %{tmp_dir: tmp_dir} do
    config = config(tmp_dir)

    desired = %{
      "skills" => [
        %{
          "name" => "Repo Review",
          "slug" => "repo-review",
          "version" => "1.0.0",
          "checksum" => "sha256:a",
          "targets" => ["agents"]
        }
      ]
    }

    state = state(config, desired: desired)

    Process.put({FakeChannel, "config_report"}, fn ->
      Process.sleep(10)
      {:ok, %{"ok" => true}}
    end)

    assert {:ok, updated} = Worker.run_once(state)
    assert %{last_sync: %DateTime{}, last_error: nil} = updated

    assert_receive {:push, "config_report",
                    %{
                      "agent" => %{
                        "host_id" => "host-1",
                        "machine_name" => "t430",
                        "token" => "REDACTED"
                      },
                      "memory" => %{"sync_interval_ms" => 5_000},
                      "telemetry" => %{"dir" => telemetry_dir},
                      "targets" => [%{"name" => "agents", "path" => ^tmp_dir}]
                    }}

    assert telemetry_dir == Path.join(tmp_dir, "telemetry")
    assert_receive {:push, "heartbeat", %{"machine_name" => "t430", "channel_rtt_ms" => rtt_ms}}
    assert is_integer(rtt_ms) and rtt_ms >= 10
    refute_received {:push, "get_desired", %{}}

    assert_receive {:install, desired_skill, install_config}
    assert desired_skill["slug"] == "repo-review"
    assert_install_config(install_config, config)

    assert_receive {:push, "sync_result", %{"status" => "synced", "results" => [result]}}

    assert %{
             "skill_name" => "Repo Review",
             "skill_slug" => "repo-review",
             "status" => "installed",
             "checksum" => "sha256:a",
             "targets" => ["agents"]
           } = result

    assert {:ok, manifest} = Manifest.read(config.manifest_path, config.machine_name)

    assert [
             %{
               checksum: "sha256:a",
               name: "Repo Review",
               owned: true,
               slug: "repo-review",
               targets: ["agents"],
               version: "1.0.0"
             }
           ] = manifest.skills

    assert {:ok, _updated_again} = Worker.run_once(state)

    refute_received {:install, _skill, _config}
    assert_receive {:push, "heartbeat", %{"machine_name" => "t430"}}
    assert_receive {:push, "sync_result", %{"status" => "synced", "results" => [noop_result]}}
    assert %{"skill_slug" => "repo-review", "status" => "noop"} = noop_result
  end

  @tag :tmp_dir
  test "run_once scans local skills and follows a saved deployment directory with no local targets",
       %{tmp_dir: tmp_dir} do
    config = %{config(tmp_dir) | targets: []}
    destination = Path.join(tmp_dir, "custom")
    local = Path.join(destination, "local-skill")
    managed = Path.join(destination, "managed-skill")
    empty = Path.join(destination, "not-a-skill")
    Enum.each([local, managed, empty], &File.mkdir_p!/1)
    File.write!(Path.join(local, "SKILL.md"), "# Local")
    File.write!(Path.join(managed, "SKILL.md"), "# Managed")
    File.write!(Path.join(managed, ".backplane-host-agent"), config.host_id)

    desired = %{
      "report_skill_inventory" => true,
      "skill_directory" => destination,
      "skills" => [
        %{
          "id" => "managed",
          "slug" => "managed-skill",
          "checksum" => "sha256:a",
          "targets" => ["agents"]
        }
      ]
    }

    assert {:ok, _state} = Worker.run_once(state(config, desired: desired))
    assert_receive {:install, _skill, %{targets: [%{name: "agents", path: ^destination}]}}

    assert_receive {:push, "skill_inventory",
                    %{"active_directory" => ^destination, "directories" => [directory | _]}}

    assert %{
             "path" => ^destination,
             "status" => "available",
             "skills" => [
               %{"name" => "local-skill", "managed" => false},
               %{"name" => "managed-skill", "managed" => true}
             ]
           } = directory

    other = Path.join(tmp_dir, "other")

    assert {:ok, _state} =
             Worker.run_once(state(config, desired: %{desired | "skill_directory" => other}))

    assert_receive {:install, _skill, %{targets: [%{name: "agents", path: ^other}]}}

    assert {:ok, %{skills: [%{target_paths: %{"agents" => ^other}}]}} =
             Manifest.read(config.manifest_path, config.machine_name)

    assert File.regular?(Path.join(local, "SKILL.md"))
  end

  @tag :tmp_dir
  test "sync installs each selected directory, preserves conflicts and stops when all are removed",
       %{tmp_dir: tmp_dir} do
    first = Path.join(tmp_dir, "first")
    second = Path.join(tmp_dir, "second")
    commands = Path.join(tmp_dir, "commands")
    config = %{config(tmp_dir) | targets: [%{name: "commands", path: commands}]}

    run = fn directories, skills ->
      desired = %{
        "skill_directories" => directories,
        "report_skill_inventory" => true,
        "skills" => skills
      }

      Worker.run_once(%{state(config, desired: desired) | installer_module: Installer})
    end

    skill = deployment_bundle(tmp_dir, "# First version")
    conflict = Path.join(second, "repo-review")
    File.mkdir_p!(conflict)
    File.write!(Path.join(conflict, "SKILL.md"), "# Local")

    assert {:error, error, _} = run.([first, second], [skill])
    assert error =~ "local_skill_conflict"
    assert File.read!(Path.join(conflict, "SKILL.md")) == "# Local"
    refute File.exists?(Path.join(first, "repo-review"))
    refute_received {:push, "get_skill_bundle", _}
    File.rename!(conflict, Path.join(second, "local"))

    assert {:ok, _} = run.([first, second], [skill])
    assert_received {:push, "get_skill_bundle", _}

    assert_received {:push, "sync_result",
                     %{
                       "results" => [
                         %{"status" => "installed", "targets" => ["agents", "commands"]}
                       ]
                     }}

    assert_received {:push, "skill_inventory",
                     %{
                       "active_directories" => [^first, ^second],
                       "directories" => [
                         %{
                           "path" => ^first,
                           "skills" => [%{"name" => "repo-review", "managed" => true}]
                         },
                         %{
                           "path" => ^second,
                           "skills" => [
                             %{"name" => "local", "managed" => false},
                             %{"name" => "repo-review", "managed" => true}
                           ]
                         }
                         | _
                       ]
                     }}

    assert {:ok,
            %{
              skills: [%{target_paths: %{"agents" => [^first, ^second], "commands" => ^commands}}]
            }} =
             Manifest.read(config.manifest_path, config.machine_name)

    read_skill = fn root -> File.read!(Path.join([root, "repo-review", "SKILL.md"])) end
    assert Enum.all?([first, second, commands], &(read_skill.(&1) == "# First version"))

    assert {:ok, _} = run.([second, first], [skill])
    assert_received {:push, "sync_result", %{"results" => [%{"status" => "noop"}]}}
    refute_received {:push, "get_skill_bundle", _}

    updated = deployment_bundle(tmp_dir, "# Updated")
    assert {:ok, _} = run.([first, second], [updated])
    assert_received {:push, "get_skill_bundle", _}
    assert Enum.all?([first, second, commands], &(read_skill.(&1) == "# Updated"))

    next = deployment_bundle(tmp_dir, "# Only active roots")
    assert {:ok, _} = run.([], [next])
    assert_received {:push, "skill_inventory", %{"active_directories" => []}}
    assert_received {:push, "sync_result", %{"results" => []}}
    assert {:ok, _} = run.([], [])
    refute_received {:push, "get_skill_bundle", _}
    assert Enum.all?([first, second, commands], &(read_skill.(&1) == "# Updated"))

    assert {:ok, _} = run.([second], [next])
    assert read_skill.(first) == "# Updated"
    assert read_skill.(second) == "# Only active roots"
    assert read_skill.(commands) == "# Only active roots"

    # Deselect the skill and retire its recorded directory in the same sync.
    assert {:ok, _} = run.([first], [])
    assert read_skill.(first) == "# Updated"
    assert read_skill.(second) == "# Only active roots"
    refute File.exists?(Path.join(commands, "repo-review"))
    assert File.read!(Path.join([second, "local", "SKILL.md"])) == "# Local"
    assert {:ok, %{skills: []}} = Manifest.read(config.manifest_path, config.machine_name)
  end

  @tag :tmp_dir
  test "run_once fetches desired state when not injected", %{tmp_dir: tmp_dir} do
    config = config(tmp_dir)

    desired = %{
      "skills" => [
        %{
          "name" => "Repo Review",
          "slug" => "repo-review",
          "checksum" => "sha256:a",
          "targets" => ["agents"]
        }
      ]
    }

    Process.put({FakeChannel, "get_desired"}, {:ok, desired})

    assert {:ok, _updated} = Worker.run_once(state(config))

    assert_receive {:push, "heartbeat", %{"machine_name" => "t430"}}
    assert_receive {:push, "get_desired", %{"skill_directories" => true}}
    assert_receive {:install, desired_skill, install_config}
    assert desired_skill["slug"] == "repo-review"
    assert_install_config(install_config, config)
    assert_receive {:push, "sync_result", %{"status" => "synced"}}
  end

  @tag :tmp_dir
  test "run_once does not update manifest when sync_result reporting fails", %{tmp_dir: tmp_dir} do
    config = config(tmp_dir)
    Process.put({FakeChannel, "sync_result"}, {:error, :socket_down})

    desired = %{
      "skills" => [
        %{
          "name" => "Repo Review",
          "slug" => "repo-review",
          "checksum" => "sha256:a",
          "targets" => ["agents"]
        }
      ]
    }

    assert {:error, :socket_down, updated} = Worker.run_once(state(config, desired: desired))
    assert updated.last_error == :socket_down

    assert_receive {:install, _desired_skill, install_config}
    assert_install_config(install_config, config)
    assert_receive {:push, "sync_result", %{"status" => "synced"}}

    assert {:ok, manifest} = Manifest.read(config.manifest_path, config.machine_name)
    assert manifest.skills == []
  end

  @tag :tmp_dir
  test "run_once records channel exits instead of crashing", %{tmp_dir: tmp_dir} do
    config = config(tmp_dir)

    assert {:error, {:channel_exit, :shutdown}, updated} =
             Worker.run_once(%{state(config) | channel_module: ExitingChannel})

    assert updated.last_error == {:channel_exit, :shutdown}
    assert_receive {:push, "config_report", %{"agent" => %{"machine_name" => "t430"}}}
  end

  @tag :tmp_dir
  test "owned worker clears dead channel and schedules reconnect on not_connected", %{
    tmp_dir: tmp_dir
  } do
    config = config(tmp_dir)
    Process.put({FakeChannel, "sync_result"}, {:error, :not_connected})

    state =
      config
      |> state(desired: %{"skills" => []})
      |> Map.merge(%{
        connect_retry_ref: nil,
        connect_opts: [],
        owns_connection?: true,
        sync_timer_ref: nil
      })

    assert {:error, :not_connected, updated} = Worker.run_once(state)

    assert updated.channel == nil
    assert updated.last_error == :not_connected
    assert is_reference(updated.connect_retry_ref)
  end

  @tag :tmp_dir
  test "run_once stores the targets actually installed in the manifest", %{tmp_dir: tmp_dir} do
    config = config(tmp_dir)
    Process.put(FakeInstaller, {:ok, ["agents"]})

    desired = %{
      "skills" => [
        %{
          "name" => "Repo Review",
          "slug" => "repo-review",
          "checksum" => "sha256:a",
          "targets" => ["agents", "commands"]
        }
      ]
    }

    assert {:ok, _updated} = Worker.run_once(state(config, desired: desired))

    assert {:ok, manifest} = Manifest.read(config.manifest_path, config.machine_name)
    assert [%{slug: "repo-review", targets: ["agents"]}] = manifest.skills
  end

  @tag :tmp_dir
  test "run_once records manifest read errors instead of crashing", %{tmp_dir: tmp_dir} do
    config = config(tmp_dir)
    File.write!(config.manifest_path, "{not-json")

    assert {:error, {:manifest_read_error, _message}, updated} =
             Worker.run_once(state(config, desired: %{"skills" => []}))

    assert {:manifest_read_error, _message} = updated.last_error
  end

  @tag :tmp_dir
  test "run_once records valid JSON manifest shape errors instead of crashing", %{
    tmp_dir: tmp_dir
  } do
    config = config(tmp_dir)
    File.write!(config.manifest_path, "[]")

    assert {:error, {:manifest_read_error, _message}, updated} =
             Worker.run_once(state(config, desired: %{"skills" => []}))

    assert {:manifest_read_error, _message} = updated.last_error
  end

  @tag :tmp_dir
  test "run_once records non-object manifest JSON errors instead of crashing", %{tmp_dir: tmp_dir} do
    for json <- ["null", "1", "\"value\"", "true"] do
      config = config(Path.join(tmp_dir, Base.encode16(json)))
      File.mkdir_p!(Path.dirname(config.manifest_path))
      File.write!(config.manifest_path, json)

      assert {:error, {:manifest_read_error, _message}, updated} =
               Worker.run_once(state(config, desired: %{"skills" => []}))

      assert {:manifest_read_error, _message} = updated.last_error
    end
  end

  @tag :tmp_dir
  test "run_once returns noop and removes manifest-owned stale skills", %{tmp_dir: tmp_dir} do
    config = config(tmp_dir)

    write_manifest(config.manifest_path, [
      %{name: "Manual", slug: "manual", checksum: "sha256:m", targets: ["agents"], owned: false},
      %{
        name: "Old Skill",
        slug: "old-skill",
        checksum: "sha256:o",
        targets: ["agents"],
        owned: true
      }
    ])

    desired = %{
      "skills" => [
        %{
          "name" => "Manual",
          "slug" => "manual",
          "checksum" => "sha256:m",
          "targets" => ["agents"]
        }
      ]
    }

    assert {:ok, _updated} = Worker.run_once(state(config, desired: desired))

    refute_received {:install, _skill, _config}
    assert_receive {:remove, removed_skill, ^config}
    assert removed_skill.slug == "old-skill"

    assert_receive {:push, "sync_result", %{"results" => results}}

    assert [
             %{"skill_slug" => "manual", "status" => "noop"},
             %{"skill_slug" => "old-skill", "status" => "removed"}
           ] = results

    assert {:ok, manifest} = Manifest.read(config.manifest_path, config.machine_name)
    assert [%{owned: false, slug: "manual"}] = manifest.skills
  end

  @tag :tmp_dir
  test "run_once retains manifest targets not removed by a partial remove", %{tmp_dir: tmp_dir} do
    config = config(tmp_dir)
    Process.put({FakeInstaller, :remove}, {:ok, ["agents"]})

    write_manifest(config.manifest_path, [
      %{
        name: "Old Skill",
        slug: "old-skill",
        checksum: "sha256:o",
        targets: ["agents", "commands"],
        owned: true
      }
    ])

    assert {:ok, _updated} = Worker.run_once(state(config, desired: %{"skills" => []}))

    assert_receive {:remove, removed_skill, ^config}
    assert removed_skill.slug == "old-skill"
    assert_receive {:push, "sync_result", %{"results" => [%{"targets" => ["agents"]}]}}

    assert {:ok, manifest} = Manifest.read(config.manifest_path, config.machine_name)
    assert [%{owned: true, slug: "old-skill", targets: ["commands"]}] = manifest.skills
  end

  @tag :tmp_dir
  test "run_once records a failed install and preserves successful removals", %{tmp_dir: tmp_dir} do
    config = config(tmp_dir)
    Process.put(FakeInstaller, {:error, :download_missing})
    write_manifest(config.manifest_path, [%{slug: "old-skill", targets: ["agents"], owned: true}])

    desired = %{
      "skills" => [
        %{
          "name" => "Repo Review",
          "slug" => "repo-review",
          "checksum" => "sha256:a",
          "targets" => ["agents"]
        }
      ]
    }

    assert {:error, "download_missing", updated} =
             Worker.run_once(state(config, desired: desired))

    assert updated.last_sync == nil
    assert updated.last_error == "download_missing"

    assert_receive {:push, "sync_result", %{"status" => "failed", "results" => [result, removal]}}

    assert %{
             "skill_slug" => "repo-review",
             "status" => "failed",
             "error" => "download_missing",
             "desired_version" => nil,
             "installed_checksum" => nil
           } = result

    assert %{"skill_slug" => "old-skill", "status" => "removed", "skill_id" => nil} = removal
    assert {:ok, %Manifest{skills: []}} = Manifest.read(config.manifest_path, config.machine_name)
  end

  @tag :tmp_dir
  test "manual refresh reports current disk metadata without reconciling or writing a manifest",
       %{tmp_dir: tmp_dir} do
    config = config(tmp_dir)
    root = Path.join(tmp_dir, "reported")

    flags = [
      {"absent", "name: absent"},
      {"allowed", "name: allowed\ndisable-model-invocation: false"},
      {"disabled", "name: disabled\ndisable-model-invocation: true"},
      {"invalid", "name: invalid\ndisable-model-invocation: 'false'"},
      {"malformed", "["}
    ]

    for {name, header} <- flags do
      path = Path.join(root, name)
      File.mkdir_p!(path)
      File.write!(Path.join(path, "SKILL.md"), "---\n#{header}\n---\nDetails.\n")
    end

    desired = %{
      "skill_directories" => [root],
      "skills" => [%{"slug" => "new", "targets" => ["agents"]}]
    }

    Process.put({FakeChannel, "get_desired"}, {:ok, desired})
    worker = state(config)
    assert %{"ok" => true, "result" => %{}} = manual_control(worker, "refresh")
    assert_received {:push, "get_desired", _}
    assert_received {:push, "skill_inventory", %{"directories" => [%{"skills" => skills} | _]}}
    values = Map.new(skills, &{&1["name"], Map.fetch(&1, "disable_model_invocation")})

    assert values == %{
             "absent" => {:ok, false},
             "allowed" => {:ok, false},
             "disabled" => {:ok, true},
             "invalid" => :error,
             "malformed" => :error
           }

    refute File.exists?(config.manifest_path)
    refute_received {:install, _, _}
    refute_received {:push, "sync_result", _}
    refute_received {:push, "heartbeat", _}
    Process.put({FakeChannel, "skill_inventory"}, {:error, :not_connected})
    assert %{"ok" => false, "error" => "refresh_failed"} = manual_control(worker, "refresh")

    assert %{"ok" => false, "error" => "unavailable"} =
             manual_control(%{worker | channel: nil}, "refresh")
  end

  @tag :tmp_dir
  test "reload from the joined channel fetches current MCP policy without syncing skills", %{
    tmp_dir: tmp_dir
  } do
    previous = :sys.get_state(ConfiguredMCP)
    on_exit(fn -> :sys.replace_state(ConfiguredMCP, fn _ -> previous end) end)
    channel = %{caller: self(), topic: "host_agent:local"}
    worker = state(config(tmp_dir))
    desired = %{"mcp_servers" => [], "native_mcp_prefixes" => ["math"], "skills" => []}
    Process.put({FakeChannel, "get_desired"}, {:ok, desired})

    assert {:noreply, ^channel} = AgentChannel.handle_message("reload_mcp", %{}, channel)
    assert_receive {:reload_mcp, _} = message
    assert {:noreply, _} = Worker.handle_info(message, %{worker | channel: nil})
    refute_received {:push, _, _}
    assert {:noreply, ^worker} = Worker.handle_info(message, worker)
    assert_received {:push, "get_desired", %{"skill_directories" => true}}
    assert ConfiguredMCP.native_prefixes() == ["math"]
    refute_received {:push, _, _}
    refute File.exists?(worker.config.manifest_path)

    Process.put({FakeChannel, "get_desired"}, {:error, :not_connected})
    assert {:noreply, %{last_error: :not_connected}} = Worker.handle_info(message, worker)
    assert ConfiguredMCP.native_prefixes() == ["math"]
  end

  @tag :tmp_dir
  test "manual sync reports installed, repaired, unchanged, removed and skipped skills",
       %{tmp_dir: tmp_dir} do
    config = config(tmp_dir)
    root = Path.join(tmp_dir, "install")
    local = Path.join(root, "local")
    File.mkdir_p!(local)
    File.write!(Path.join(local, "SKILL.md"), "# Local")
    skill = Map.put(deployment_bundle(tmp_dir, "# Published version"), "targets", ["agents"])
    conflict = %{skill | "slug" => "local"}
    invalid = %{skill | "slug" => "bad/slug"}
    desired = %{"skill_directories" => [root], "skills" => [skill, conflict, invalid]}
    worker = %{state(config) | installer_module: Installer}

    sync = fn policy ->
      Process.put({FakeChannel, "get_desired"}, {:ok, policy})
      assert %{"ok" => true, "result" => counts} = manual_control(worker, "sync")
      assert_received {:push, "skill_inventory", _}
      assert_received {:push, "sync_result", _}
      counts
    end

    assert sync.(desired) == %{
             "installed" => 1,
             "updated" => 0,
             "unchanged" => 0,
             "removed" => 0,
             "conflicts" => 1,
             "failed" => 1
           }

    installed = Path.join([root, "repo-review", "SKILL.md"])
    assert File.read!(installed) == "# Published version"

    assert {:ok, %{skills: [%{slug: "repo-review"}]}} =
             Manifest.read(config.manifest_path, "t430")

    assert %{"unchanged" => 1, "updated" => 0} = sync.(%{desired | "skills" => [skill]})
    File.rm!(installed)
    assert %{"updated" => 1} = sync.(%{desired | "skills" => [skill]})
    assert File.read!(installed) == "# Published version"
    assert %{"removed" => 1} = sync.(%{desired | "skills" => []})
    refute File.exists?(installed)
    assert File.read!(Path.join(local, "SKILL.md")) == "# Local"

    assert sync.(%{desired | "skill_directories" => []}) == %{
             "installed" => 0,
             "updated" => 0,
             "unchanged" => 0,
             "removed" => 0,
             "conflicts" => 0,
             "failed" => 0
           }

    refute_received {:push, "config_report", _}

    Process.put({FakeChannel, "skill_inventory"}, {:error, :not_connected})
    assert %{"ok" => false, "error" => "sync_failed"} = manual_control(worker, "sync")
  end

  @tag :tmp_dir
  test "initialization refuses an unreadable manifest before staging or reporting a sync",
       %{tmp_dir: tmp_dir} do
    config = config(tmp_dir)
    path = Path.join([tmp_dir, "repo-review", "SKILL.md"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "# Local")
    File.write!(config.manifest_path, "invalid JSON")
    desired = %{"skill_directories" => [tmp_dir], "skills" => []}
    worker = state(config, desired: desired)

    assert %{"ok" => false, "error" => "sync_failed"} =
             manual_control(worker, {:reset, String.duplicate("a", 64)})

    assert File.read!(path) == "# Local"
    assert File.read!(config.manifest_path) == "invalid JSON"
    refute_received {:push, _, _}
    refute_received {:install, _, _}
    refute_received {:remove, _, _}
  end

  defp manual_control(worker, op) do
    id = "9ef8fcdf-0aa4-4cab-8bc6-7d929024292e"
    channel = %{caller: self(), topic: "host_agent:local", hooks: %{}}

    request =
      case op do
        {:reset, revision} -> %{"call_id" => id, "operation" => "reset", "revision" => revision}
        _ -> %{"call_id" => id, "operation" => op}
      end

    assert {:noreply, ^channel} =
             AgentChannel.handle_message("skill_action_request", request, channel)

    assert_receive {:skill_control, _, ^id, ^op} = message
    assert {:noreply, _} = Worker.handle_info(message, worker)
    owner = self()

    assert_receive {:"$gen_cast",
                    {:push, "skill_action_result", %{"call_id" => ^id} = result, ^owner}}

    result
  end

  defp deployment_bundle(tmp_dir, contents) do
    archive = Path.join(tmp_dir, "repo-review.tar.gz")

    :ok =
      :erl_tar.create(String.to_charlist(archive), [{~c"repo-review/SKILL.md", contents}], [
        :compressed
      ])

    bytes = File.read!(archive)

    chunk = %{
      "chunk_index" => 0,
      "chunk_count" => 1,
      "encoding" => "base64",
      "data" => Base.encode64(bytes)
    }

    Process.put({FakeChannel, "get_skill_bundle"}, {:ok, chunk})

    %{
      "id" => "repo-review",
      "slug" => "repo-review",
      "name" => "Repo Review",
      "targets" => ["agents", "commands"],
      "checksum" => "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower),
      "bundle" => %{"transport" => "websocket", "event" => "get_skill_bundle"}
    }
  end

  defp socket_supervisor(id) do
    start_supervised!(%{
      id: id,
      start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]},
      type: :supervisor,
      restart: :temporary
    })
  end

  defp state(config, opts \\ []) do
    %{
      channel: self(),
      channel_module: FakeChannel,
      config: config,
      desired: Keyword.get(opts, :desired),
      installer_module: FakeInstaller,
      last_error: nil,
      last_sync: nil
    }
  end

  defp config(tmp_dir) do
    %{
      host_id: "host-1",
      hub_url: "http://localhost:4220",
      interval_ms: 60_000,
      machine_name: "t430",
      manifest_path: Path.join(tmp_dir, "manifest.json"),
      token: "host-token",
      work_dir: tmp_dir,
      http_bind: "127.0.0.1",
      http_port: 4222,
      memory: %{
        enabled: true,
        db_path: Path.join(tmp_dir, "memory/host_agent_memory.db"),
        sync_interval_ms: 5_000,
        sync_batch_size: 50
      },
      telemetry: %{
        enabled: true,
        dir: Path.join(tmp_dir, "telemetry"),
        sync_interval_ms: 10_000,
        sync_batch_size: 100,
        retention_days: 14
      },
      targets: [%{name: "agents", runtime: "agent-skills", path: tmp_dir, enabled: true}]
    }
  end

  defp write_manifest(path, skills) do
    File.write!(
      path,
      Formata.JSON.encode!(%{schema_version: 1, machine_name: "t430", skills: skills})
    )
  end

  defp assert_install_config(install_config, config) do
    assert install_config.machine_name == config.machine_name
    assert install_config.manifest_path == config.manifest_path
    assert install_config.targets == config.targets
    assert install_config.channel == self()
    assert install_config.channel_module == FakeChannel
  end

  defp alive_pid do
    spawn(fn ->
      receive do
        :stop -> :ok
      end
    end)
  end

  defp stop_pid(pid) do
    if Process.alive?(pid), do: send(pid, :stop)
  end
end
