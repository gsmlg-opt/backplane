defmodule Backplane.HostAgent.Memory.CaptureRuntimeTest do
  use ExUnit.Case, async: false

  alias Backplane.HostAgent.Collectors.Scheduler
  alias Backplane.HostAgent.Memory.{CapturePolicy, CaptureSupervisor, EventEnvelope}
  alias Backplane.HostAgent.{Reporter, Worker}
  alias Backplane.HostAgent.Memory.Spool.Turso, as: Spool

  @moduletag :tmp_dir

  defmodule ChannelProvider do
    def channel do
      owner = :persistent_term.get({__MODULE__, :owner})
      send(owner, :channel_requested)

      case :persistent_term.get({__MODULE__, :result}, nil) do
        {:raise, reason} -> raise reason
        {:exit, reason} -> exit(reason)
        channel -> channel
      end
    end
  end

  defmodule FakeChannel do
    def push({owner, policy}, "config_report", report) do
      send(owner, {:config_report, report["capture"]})
      {:ok, %{"capture_policy" => policy}}
    end

    def push(_channel, event, _payload) when event in ["heartbeat", "sync_result"], do: {:ok, %{}}

    def push(channel, "memory_events", payload) do
      send(channel, {:memory_events, payload})

      {:ok,
       %{
         "batch_id" => payload["batch_id"],
         "results" =>
           Enum.map(payload["events"], &%{"event_id" => &1["event_id"], "status" => "accepted"})
       }}
    end
  end

  setup do
    previous_runtime = Application.get_env(:backplane_host_agent, :capture_runtime)
    :persistent_term.put({ChannelProvider, :owner}, self())
    :persistent_term.put({ChannelProvider, :result}, nil)

    on_exit(fn ->
      :persistent_term.erase({ChannelProvider, :owner})
      :persistent_term.erase({ChannelProvider, :result})
      restore_env(:capture_runtime, previous_runtime)
    end)
  end

  test "capture supervisor owns a distinct durable spool and uploader", %{tmp_dir: dir} do
    names = names()
    db_path = Path.join(dir, "nested/capture.db")
    config = capture_config(db_path, names)

    assert {:ok, supervisor} = CaptureSupervisor.start_link(config)

    assert %{
             host_id: "host",
             config: %{host_id: "host"},
             spool: spool,
             spool_module: Spool
           } =
             runtime =
             Application.fetch_env!(:backplane_host_agent, :capture_runtime)

    assert spool == names.spool
    assert is_pid(Process.whereis(names.spool))
    assert is_pid(Process.whereis(names.uploader))
    refute Map.has_key?(runtime, :recall_cache)
    refute Map.has_key?(runtime, :memory_proxy_module)

    assert %{
             max_spool_bytes: 67_108_864,
             max_event_age_ms: 2_592_000_000,
             retry_base_ms: 1_000,
             retry_max_ms: 300_000,
             compaction_batch_size: 100
           } = :sys.get_state(names.spool)

    assert {:ok, _} = Spool.append(names.spool, event("survives"))
    Supervisor.stop(supervisor)

    assert {:ok, restarted} = CaptureSupervisor.start_link(config)
    assert [%{"event_id" => "survives"}] = Spool.next_batch(names.spool, 100, 524_288)
    Supervisor.stop(restarted)
  end

  test "config replies apply bounded limits without discarding queued events or changing local capture",
       %{tmp_dir: dir} do
    names = names()
    config = capture_config(Path.join(dir, "limits.db"), names)

    config =
      Map.merge(config, %{
        batch_size: 2,
        spool_max_age_days: 30,
        spool_max_bytes: 100_000,
        clock: fn -> ~U[2026-09-07 10:00:00Z] end
      })

    {:ok, supervisor} = CaptureSupervisor.start_link(config)

    host = %{
      host_id: "host",
      machine_name: "capture-test",
      manifest_path: Path.join(dir, "manifest.json"),
      capture: config
    }

    assert {:ok, _} = Spool.append(names.spool, event("one"))
    assert {:ok, _} = Spool.append(names.spool, event("two"))
    assert %{age_warning: true} = Spool.stats(names.spool)

    policy = %{
      "protocol" => "capture_policy.v1",
      "batch_size" => 10,
      "batch_bytes" => 50,
      "spool_max_age_days" => 40,
      "spool_max_bytes" => 1,
      "enabled" => false,
      "db_path" => "ignored"
    }

    state = %{config: host, channel_module: FakeChannel, channel: {self(), policy}, desired: %{}}
    assert {:ok, state} = Worker.run_once(state)
    assert_receive {:config_report, %{"spool_max_bytes" => 100_000, "spool_max_age_days" => 30}}
    assert %{age_warning: false, pending_depth: 2} = Spool.stats(names.spool)
    assert {:error, :spool_full} = Spool.append(names.spool, event("three"))
    assert {:ok, _} = Worker.run_once(state)
    assert_receive {:config_report, report}
    assert report["spool_max_bytes"] == 1
    assert report["batch_size"] == 2
    assert report["batch_bytes"] == 50
    assert report["spool_max_age_days"] == 40
    assert report["enabled"]
    assert report["db_path"] == config.db_path
    assert CapturePolicy.limits("another-host") == %{}

    :persistent_term.put({ChannelProvider, :result}, self())
    send(names.uploader, :drain)
    assert_receive {:memory_events, %{"events" => [%{"event_id" => "one"}]}}, 1_000
    assert eventually(fn -> Spool.stats(names.spool).pending_depth == 1 end)
    assert Spool.stats(names.spool).dead_letter_count == 0

    local = Map.put(host, :capture_spool_overrides, [:spool_max_age_days, :spool_max_bytes])
    smaller = %{policy | "batch_size" => 1, "batch_bytes" => 100_000}
    assert :ok = CapturePolicy.apply_reply(local, %{"capture_policy" => smaller})
    assert %{age_warning: true} = Spool.stats(names.spool)
    assert {:ok, _} = Spool.append(names.spool, event("three"))
    send(names.uploader, :drain)
    assert_receive {:memory_events, %{"events" => [%{"event_id" => "two"}]}}, 1_000
    assert eventually(fn -> Spool.stats(names.spool).pending_depth == 1 end)

    for reply <- [%{"capture_policy" => %{policy | "batch_size" => 101}}, %{"ok" => true}] do
      :ok = CapturePolicy.apply_reply(host, %{"capture_policy" => policy})
      assert :ok = CapturePolicy.apply_reply(host, reply)
      assert CapturePolicy.limits("host") == %{}
      assert Reporter.config_report(host)["capture"]["spool_max_age_days"] == 30
    end

    Supervisor.stop(supervisor)
  end

  test "capture supervisor starts the collector scheduler only when collectors are enabled",
       %{tmp_dir: dir} do
    names = names()
    base = capture_config(Path.join(dir, "capture.db"), names)

    collectors = %{
      enabled: true,
      state_path: Path.join(dir, "collector_state.json"),
      interval_ms: 900_000,
      initial_delay_ms: 3_600_000
    }

    assert {:ok, supervisor} = CaptureSupervisor.start_link(base)
    refute Enum.any?(Supervisor.which_children(supervisor), &match?({Scheduler, _, _, _}, &1))
    Supervisor.stop(supervisor)

    config =
      Map.merge(base, %{
        collectors: collectors,
        scheduler_name: :"scheduler_#{names.spool}",
        host_label: "box-label",
        batch_bytes: 100_000
      })

    assert {:ok, supervisor} = CaptureSupervisor.start_link(config)

    assert {_, scheduler, _, _} =
             Enum.find(Supervisor.which_children(supervisor), &match?({Scheduler, _, _, _}, &1))

    scheduler_state = :sys.get_state(scheduler)
    assert scheduler_state.host_label == "box-label"
    assert scheduler_state.max_bytes < 100_000 and scheduler_state.max_bytes > 90_000
    Supervisor.stop(supervisor)
  end

  test "capture supervisor resolves the named spool encryption facility without reporting its key",
       %{
         tmp_dir: dir
       } do
    names = names()
    db_path = Path.join(dir, "encrypted-capture.db")
    env_name = "BACKPLANE_CAPTURE_RUNTIME_KEY_#{System.unique_integer([:positive])}"
    raw_key = Base.encode64(:crypto.strong_rand_bytes(32))
    System.put_env(env_name, raw_key)
    on_exit(fn -> System.delete_env(env_name) end)

    config =
      db_path
      |> capture_config(names)
      |> Map.put(:encryption_key_env, env_name)

    assert {:ok, supervisor} = CaptureSupervisor.start_link(config)
    assert {:ok, _} = Spool.append(names.spool, event("encrypted-runtime"))
    assert [%{"event_id" => "encrypted-runtime"}] = Spool.next_batch(names.spool, 100, 524_288)

    runtime = Application.fetch_env!(:backplane_host_agent, :capture_runtime)
    assert runtime.config.encryption_key_env == env_name
    refute inspect(runtime) =~ raw_key

    %{store: store} = :sys.get_state(names.spool)

    assert {:ok, %Turso.Result{rows: [%{"envelope_json" => stored}]}} =
             Backplane.HostAgent.Memory.Store.query(
               store,
               "SELECT envelope_json FROM capture_event_spool"
             )

    assert String.starts_with?(stored, "bpenc:v1:")
    refute stored =~ "encrypted-runtime"
    Supervisor.stop(supervisor)
  end

  test "disabled capture supervisor is ignored", %{tmp_dir: dir} do
    assert :ignore =
             CaptureSupervisor.start_link(%{
               enabled: false,
               db_path: Path.join(dir, "capture.db")
             })
  end

  test "capture supervisor restarts the spool and uploader after owned Store exits normally", %{
    tmp_dir: dir
  } do
    names = names()
    config = capture_config(Path.join(dir, "capture.db"), names)
    assert {:ok, supervisor} = CaptureSupervisor.start_link(config)

    old_spool = Process.whereis(names.spool)
    old_uploader = Process.whereis(names.uploader)
    %{store: store} = :sys.get_state(old_spool)
    spool_ref = Process.monitor(old_spool)

    GenServer.stop(store, :normal)
    assert_receive {:DOWN, ^spool_ref, :process, ^old_spool, _reason}, 1_000

    assert new_spool = await_replacement(names.spool, old_spool)
    assert Process.whereis(names.uploader) == old_uploader
    assert Process.alive?(old_uploader)
    assert %{store: new_store} = :sys.get_state(new_spool)
    assert new_store != store
    assert Process.alive?(new_store)
    assert {:ok, _} = Spool.append(new_spool, event("after-restart"))
    assert [%{"event_id" => "after-restart"}] = Spool.next_batch(new_spool, 100, 524_288)

    Supervisor.stop(supervisor)
  end

  test "periodic drain survives disconnect and uses a fresh channel after reconnect", %{
    tmp_dir: dir
  } do
    names = names()

    config =
      Path.join(dir, "capture.db")
      |> capture_config(names)
      |> Map.put(:upload_interval_ms, 10)

    assert {:ok, supervisor} = CaptureSupervisor.start_link(config)

    assert {:ok, _} = Spool.append(names.spool, event("reconnect"))
    uploader = Process.whereis(names.uploader)

    assert_receive :channel_requested, 200
    assert Process.alive?(uploader)
    assert [%{"event_id" => "reconnect"}] = Spool.next_batch(names.spool, 100, 524_288)

    channel = self()
    :persistent_term.put({ChannelProvider, :result}, channel)

    assert_receive :channel_requested, 200
    assert_receive {:memory_events, %{"events" => [%{"event_id" => "reconnect"}]}}, 200
    assert eventually(fn -> Spool.next_batch(names.spool, 100, 524_288) == [] end)

    Supervisor.stop(supervisor)
  end

  test "channel provider failures do not crash the uploader", %{tmp_dir: dir} do
    names = names()

    assert {:ok, supervisor} =
             CaptureSupervisor.start_link(capture_config(Path.join(dir, "capture.db"), names))

    uploader = Process.whereis(names.uploader)

    for failure <- [{:raise, "provider exploded"}, {:exit, :provider_closed}] do
      :persistent_term.put({ChannelProvider, :result}, failure)
      send(uploader, :drain)
      assert_receive :channel_requested
      assert Process.alive?(uploader)
    end

    Supervisor.stop(supervisor)
  end

  defp capture_config(db_path, names) do
    %{
      enabled: true,
      db_path: db_path,
      host_id: "host",
      name: names.supervisor,
      spool_name: names.spool,
      uploader_name: names.uploader,
      channel_provider: ChannelProvider,
      channel_module: FakeChannel,
      upload_interval_ms: 0,
      batch_size: 100,
      batch_bytes: 524_288
    }
  end

  defp names do
    suffix = System.unique_integer([:positive])

    %{
      supervisor: :"capture_supervisor_#{suffix}",
      spool: :"capture_spool_#{suffix}",
      uploader: :"capture_uploader_#{suffix}"
    }
  end

  defp eventually(fun, attempts \\ 100)
  defp eventually(_fun, 0), do: false

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end

  defp event(event_id) do
    payload = %{"prompt" => event_id}

    %{
      schema_version: 1,
      event_id: event_id,
      idempotency_key: "idem-#{event_id}",
      integration: "claude_code",
      host_id: "host",
      agent_id: "agent",
      event_type: "claude_code.user_prompt",
      occurred_at: "2026-08-03T10:00:00Z",
      session_id: "session",
      payload: payload,
      payload_hash: EventEnvelope.payload_hash(payload),
      privacy: %{"filtered" => false, "redactions" => 0}
    }
  end

  defp await_replacement(name, old_pid, attempts \\ 100)
  defp await_replacement(_name, _old_pid, 0), do: nil

  defp await_replacement(name, old_pid, attempts) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old_pid ->
        pid

      _ ->
        Process.sleep(10)
        await_replacement(name, old_pid, attempts - 1)
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:backplane_host_agent, key)
  defp restore_env(key, value), do: Application.put_env(:backplane_host_agent, key, value)
end
