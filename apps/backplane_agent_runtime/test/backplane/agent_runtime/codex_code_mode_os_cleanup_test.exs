defmodule Backplane.AgentRuntime.CodexCodeModeOSCleanupTest do
  use ExUnit.Case, async: false
  alias Backplane.AgentRuntime.Codex.{CodeMode, ResourceRegistry}
  alias Backplane.AgentRuntime.Error

  @native_capability CodeMode.lifecycle_capability(%{})

  if match?({:unsupported, _reason}, @native_capability) do
    @moduletag skip: "native Code Mode lifecycle capability unavailable"
  end

  test "timing out CPU-bound JavaScript terminates the actual QuickBEAM process" do
    runner = Backplane.AgentRuntime.Codex.CodeMode.RunnerLaunch.executable(nil)
    assert is_binary(runner), "real QuickBEAM is required"
    registry = start_supervised!(ResourceRegistry)
    supervisor = start_supervised!(Task.Supervisor)
    parent = self()

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        CodeMode.execute(registry, "cpu", "notify('loop started'); while (true) {}",
          code_mode_runner: runner,
          timeout: 6_000,
          execution_context: %{
            emit: fn event ->
              send(parent, event)
              :ok
            end
          },
          dispatcher: fn _, _ -> {:ok, nil} end
        )
      end)

    assert_receive %{type: :custom_tool_call_output, output: "loop started"}, 5_000
    {:ok, workers} = ResourceRegistry.worker_supervisor(registry)
    worker = await_worker(workers, System.monotonic_time(:millisecond) + 2_000)
    {:os_pid, os_pid} = :sys.get_state(worker).port |> Port.info(:os_pid)

    on_exit(fn ->
      if running?(os_pid), do: System.cmd("kill", ["-KILL", Integer.to_string(os_pid)])
    end)

    assert {:error, %Error{class: :timeout}} = Task.await(task, 8_000)
    deadline = System.monotonic_time(:millisecond) + 1_000
    await_stopped(os_pid, deadline)
  end

  test "cleanup confirms an already reaped process without sending another signal" do
    port =
      Port.open({:spawn_executable, System.find_executable("sh")}, [
        :binary,
        :exit_status,
        args: ["-c", "read -r command"]
      ])

    {:os_pid, os_pid} = Port.info(port, :os_pid)
    {:ok, %{starttime: starttime}} = CodeMode.ProcessObserver.identity(os_pid)

    assert Port.command(port, "release\n")
    assert_receive {^port, {:exit_status, 0}}, 2_000
    assert :ok = CodeMode.Worker.cleanup_identity(%{pid: os_pid, starttime: starttime})
  end

  @tag :tmp_dir
  test "an invalid ready handshake hides Code Mode and retires the failed runner", %{tmp_dir: dir} do
    launcher = Path.join(dir, "invalid-runner")

    File.write!(launcher, """
    #!/bin/sh
    echo "$$" > "$0.pid"
    printf 'invalid ready frame\n'
    IFS= read -r command
    """)

    File.chmod!(launcher, 0o755)
    registry = start_supervised!(ResourceRegistry)
    assert CodeMode.contracts(%{resource_registry: registry, code_mode_runner: launcher}) == []
    pid = launcher |> Kernel.<>(".pid") |> File.read!() |> String.trim() |> String.to_integer()
    await_stopped(pid, System.monotonic_time(:millisecond) + 1_000)

    assert {:error, %Error{class: :malformed_result}} =
             CodeMode.execute(registry, "invalid-boot", "return 1;",
               code_mode_runner: launcher,
               dispatcher: fn _, _ -> flunk("started a tool before ready") end
             )

    assert {:ok, workers} = ResourceRegistry.worker_supervisor(registry)
    assert DynamicSupervisor.which_children(workers) == []
  end

  @tag :tmp_dir
  test "malformed errors and unconfirmed execution failures stay host errors", %{tmp_dir: dir} do
    registry = start_supervised!(ResourceRegistry)
    launcher = Path.join(dir, "error-runner")
    protocol = CodeMode.Runner.protocol_version()

    File.write!(launcher, """
    #!/bin/sh
    echo '{"type":"ready","protocol":#{protocol},"engine":"test"}'
    IFS= read -r command || exit 0
    cat "$0.frame"
    IFS= read -r command
    """)

    File.chmod!(launcher, 0o755)

    for {frame, expected} <- [
          {%{error: %{class: "execution_failure", message: "worker failure"}},
           :execution_failure},
          {%{source: "javascript", error: nil}, :malformed_result},
          {%{source: "javascript", error: %{class: "execution_failure", message: nil}},
           :malformed_result},
          {%{source: "javascript", error: %{class: "unknown_class", message: "bad class"}},
           :malformed_result}
        ] do
      File.write!(launcher <> ".frame", JSON.encode!(Map.put(frame, :type, "error")) <> "\n")

      assert {:error, %Error{class: ^expected}} =
               CodeMode.execute(registry, "runner-error", "return 1;",
                 code_mode_runner: launcher,
                 dispatcher: fn _, _ -> flunk("unexpected nested tool") end
               )
    end
  end

  defp await_worker(supervisor, deadline) do
    case DynamicSupervisor.which_children(supervisor) do
      [{_, pid, _, _}] ->
        pid

      [] ->
        assert System.monotonic_time(:millisecond) < deadline

        receive do
        after
          5 -> :ok
        end

        await_worker(supervisor, deadline)
    end
  end

  defp await_stopped(pid, deadline) do
    if running?(pid) do
      assert System.monotonic_time(:millisecond) < deadline,
             "QuickBEAM OS process survived worker termination"

      receive do
      after
        5 -> :ok
      end

      await_stopped(pid, deadline)
    end
  end

  defp running?(pid) do
    case CodeMode.ProcessObserver.identity(pid) do
      {:ok, %{state: state}} -> state not in ["Z", "X"]
      {:error, reason} when reason in [:enoent, :esrch] -> false
    end
  end
end
