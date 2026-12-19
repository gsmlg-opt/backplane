defmodule Backplane.Plugins.GitCommandTest do
  use ExUnit.Case, async: false

  alias Backplane.Plugins.Git

  test "commands bound output, time and temporary storage" do
    assert {:error, :git_timeout} = Git.command(["--version"], [], timeout: 0)
    assert {:error, :git_output_too_large} = Git.command(["--version"], [], max_output_bytes: 2)

    result =
      Git.temporary(
        fn path ->
          File.write!(Path.join(path, "large"), "already over budget")
          Git.command(["--version"])
        end,
        max_temp_bytes: 4
      )

    assert {:error, :git_space_exceeded} = result
  end

  test "owner death closes an in-flight connection and removes its workspace" do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    url = "https://127.0.0.1:#{port}/repo"
    {:ok, env} = Git.credential_env(url, [])
    observer = self()

    pid =
      spawn(fn ->
        Git.temporary(fn path ->
          send(observer, {:workspace, path})
          Git.command(["-C", path, "ls-remote", "--", url], env)
        end)
      end)

    assert_receive {:workspace, path}, 2_000
    assert {:ok, connection} = :gen_tcp.accept(socket, 5_000)
    assert {:ok, _tls_handshake} = :gen_tcp.recv(connection, 0, 3_000)
    Process.exit(pid, :kill)
    assert {:error, :closed} = :gen_tcp.recv(connection, 0, 3_000)
    assert wait_removed(path, 100)
  end

  defp wait_removed(path, 0), do: not File.exists?(path)

  defp wait_removed(path, left) do
    if File.exists?(path) do
      Process.sleep(10)
      wait_removed(path, left - 1)
    else
      true
    end
  end
end
