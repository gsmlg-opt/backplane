defmodule Backplane.HostAgent.ShellHistory.SocketTest do
  use ExUnit.Case, async: false
  alias Backplane.HostAgent.ShellHistory.Runtime

  @tag timeout: 30_000
  test "the packaged CLI sees the private store and no HTTP endpoint is needed" do
    # Keep the path below the 104-byte sockaddr_un limit even in a deep checkout.
    dir =
      Path.join(
        "/tmp",
        "bp-history-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    {user, 0} = System.cmd("id", ["-un"])

    config = %{
      work_dir: dir,
      host_id: "testhost",
      socket_url: "ws://localhost/",
      shell_history: %{
        account: String.trim(user),
        enabled: true,
        sync: false,
        agent_search: false
      }
    }

    assert {:ok, {_, service} = runtime} = Runtime.ensure_started(config, nil)

    try do
      assert {:ok, ^runtime} = Runtime.ensure_started(config, runtime)
      {:links, links} = Process.info(self(), :links)
      refute service in links
      root = Path.join(dir, "shell_history")
      socket = Path.join(root, "history.sock")
      wait_for(socket, 200)
      assert Bitwise.band(File.stat!(root).mode, 0o777) == 0o700
      assert Bitwise.band(File.stat!(socket).mode, 0o777) == 0o600

      assert {:ok, conn} =
               :gen_tcp.connect({:local, socket}, 0, [:binary, active: false, packet: 4], 2000)

      input = %{
        "op" => "record",
        "seq" => 1,
        "session_id" => "s1",
        "shell" => "zsh",
        "occurred_at" => System.system_time(:second),
        "command" => "mix test",
        "cwd" => dir
      }

      :ok = :gen_tcp.send(conn, Formata.JSON.encode!(input))
      assert {:ok, data} = :gen_tcp.recv(conn, 0, 2000)
      assert %{"ok" => true} = Formata.JSON.decode!(data)
      :gen_tcp.close(conn)
      script = Application.app_dir(:backplane_host_agent, "priv/shell_history/backplane-history")

      assert {out, 0} =
               System.cmd("python3", [script, "search", "mix"],
                 env: [{"BACKPLANE_HISTORY_DIR", root}]
               )

      assert %{"events" => [%{"command" => "mix test", "exit_code" => nil}]} =
               Formata.JSON.decode!(out)
    after
      Runtime.stop(runtime)
    end
  end

  defp wait_for(_, 0), do: flunk("history socket did not start")

  defp wait_for(path, n) do
    unless File.exists?(path) do
      Process.sleep(15)
      wait_for(path, n - 1)
    end
  end
end
