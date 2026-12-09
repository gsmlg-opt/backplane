defmodule Backplane.AgentRuntime.CodexCommandEnvironmentTest do
  use ExUnit.Case, async: false

  alias Backplane.AgentRuntime.{Codex, Command, Error}
  alias Backplane.AgentRuntime.Codex.ResourceRegistry
  alias Backplane.AgentRuntime.Tools.LocalCommand

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @markers ["EXEC_ENV_KEEP", "EXEC_ENV_OTHER", "EXEC_ENV_MISSING"]

  unless match?({:unix, :linux}, :os.type()) and File.dir?("/proc/self") do
    @moduletag skip: "local command environment transport coverage requires Linux /proc"
  end

  setup do
    previous = Map.new(@markers, &{&1, System.get_env(&1)})
    System.put_env(%{"EXEC_ENV_KEEP" => "first", "EXEC_ENV_OTHER" => "second"})
    System.delete_env("EXEC_ENV_MISSING")

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  for {transport, options, tty} <- [
        {:pipe, [], false},
        {:pipe_broker, [pipe_stdin: true], false},
        {:pty, [pty: true], true}
      ] do
    for {mode, options, expected} <- [
          {:default, options, "first|second|unset"},
          {:selected, options ++ [inherit_environment: ["EXEC_ENV_KEEP", "EXEC_ENV_MISSING"]],
           "first|unset|unset"},
          {:disabled, options ++ [inherit_environment: false], "unset|unset|unset"}
        ] do
      test "exec_command #{mode} inheritance through #{transport}", %{tmp_dir: root} do
        context = context(root, unquote(options))

        for shell <- [nil, System.find_executable("sh")] do
          args = %{
            "cmd" =>
              "printf '%s|%s|%s' \"${EXEC_ENV_KEEP-unset}\" \"${EXEC_ENV_OTHER-unset}\" \"${EXEC_ENV_MISSING-unset}\"",
            "login" => false,
            "tty" => unquote(tty),
            "yield_time_ms" => 1_000
          }

          args = if shell, do: Map.put(args, "shell", shell), else: args

          assert {:ok, %{exit_code: 0, output: unquote(expected)}} =
                   Codex.call(context, "exec_command", args)
        end
      end
    end
  end

  test "inheritance resolves current values at launch and keeps them out of retained metadata", %{
    tmp_dir: root
  } do
    context = context(root, inherit_environment: ["EXEC_ENV_KEEP", "EXEC_ENV_MISSING"])
    keep = "launch-value-#{System.unique_integer([:positive])}"
    missing = "new-value-#{System.unique_integer([:positive])}"
    System.put_env(%{"EXEC_ENV_KEEP" => keep, "EXEC_ENV_MISSING" => missing})

    args = %{
      "cmd" =>
        "printf 'READY\\n'; read input; printf '%s|%s' \"$EXEC_ENV_KEEP\" \"$EXEC_ENV_MISSING\"",
      "login" => false,
      "yield_time_ms" => 100
    }

    assert {:ok, %{session_id: session, output: "READY"}} =
             Codex.call(context, "exec_command", args)

    retained =
      :erlang.term_to_binary({
        context.command,
        Codex.definitions(),
        args,
        :sys.get_state(context.command.server),
        :sys.get_state(context.session_registry)
      })

    refute retained =~ keep
    refute retained =~ missing

    assert {:ok, %{exit_code: 0, output: output}} =
             Codex.call(context, "write_stdin", %{
               "session_id" => session,
               "chars" => "continue\n",
               "yield_time_ms" => 1_000
             })

    assert output == keep <> "|" <> missing
  end

  test "invalid inheritance settings are rejected without echoing their contents" do
    for invalid <- [true, nil, %{"SECRET" => "value"}, [42], [""], ["NAME=value"], ["NUL\0"]] do
      assert {:error, %Error{class: :validation, message: message}} =
               LocalCommand.start_link(name: nil, inherit_environment: invalid)

      refute message =~ "SECRET"
      refute message =~ "value"
    end
  end

  defp context(root, options) do
    backend = start_supervised!({LocalCommand, [name: nil] ++ options})
    registry = start_supervised!(ResourceRegistry)

    {:ok, command} =
      Command.new(%{adapter: LocalCommand, server: backend, allowed_environment: %{}})

    %{
      workspace: root,
      command: command,
      caller: %{run_id: "environment"},
      session_registry: registry
    }
  end
end
