# MIX_ENV=test mix run --no-start scripts/shell_history_demo.exs
# Synthetic events only. No shell hooks, network requests or production connections.
unless Mix.env() == :test and Backplane.Repo.config()[:database] == "backplane_test" do
  raise "Use the isolated backplane_test database"
end

{:ok, _} = Application.ensure_all_started(:backplane_system)
{:ok, _} = Application.ensure_all_started(:ex_turso)
Ecto.Adapters.SQL.Sandbox.mode(Backplane.Repo, :manual)
ExUnit.start()

defmodule ShellHistoryDemo do
  use ExUnit.Case, async: false
  alias Backplane.HostAgent.Memory.Store
  alias Backplane.HostAgent.ShellHistory.{Endpoint, Local, Sync}
  alias Backplane.Memory.{Record, ShellHistory}

  @tag :tmp_dir
  test "two isolated mirrors, real PostgreSQL, lost ACK and offline deletion", %{tmp_dir: dir} do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Backplane.Repo)
    group = Ecto.UUID.generate()
    before_count = Backplane.Repo.aggregate(Record, :count)

    [a, b] =
      for name <- [:a, :b] do
        host = Ecto.UUID.generate()

        store =
          start_supervised!(
            {Store, id: name, database: Path.join(dir, "#{name}.db"), pool_size: 1}
          )

        opts = [store: store, host_id: host, account: "demo", sync: true]
        assert :ok = Local.init(store, opts)

        assert {:ok, _} =
                 ShellHistory.grant(%{
                   group_id: group,
                   host_id: host,
                   account: "demo",
                   permissions: [:push, :pull],
                   expires_at: DateTime.add(DateTime.utc_now(), 3600)
                 })

        %{store: store, host: host, opts: opts, call: &ShellHistory.request(host, &1, &2)}
      end

    base = %{
      "op" => "record",
      "shell" => "bash",
      "seq" => 1,
      "session_id" => "one",
      "command" => "mix test",
      "cwd" => Path.join(dir, "demo"),
      "occurred_at" => System.system_time(:second),
      "exit_code" => 0,
      "duration_ms" => 300
    }

    assert {:ok, %{"event_id" => id}} = Endpoint.dispatch(base, a.opts)

    assert {:ok, _} =
             Endpoint.dispatch(
               Map.merge(base, %{"session_id" => "two", "shell" => "zsh"}),
               a.opts
             )

    assert {:error, :filtered} =
             Endpoint.dispatch(Map.put(base, "command", "export PASSWORD=synthetic"), a.opts)

    lost = fn message, payload ->
      result = a.call.(message, payload)
      if message == "shell_history_push", do: {:error, :offline}, else: result
    end

    assert {:error, _} = Sync.run(a.store, lost, a.opts)
    assert {:ok, %{"pending" => 0}} = Sync.run(a.store, a.call, a.opts)
    assert {:ok, %{"pulled" => 2, "pending" => 0}} = Sync.run(b.store, b.call, b.opts)
    offline = fn _, _ -> {:error, :offline} end
    assert {:error, _} = Sync.run(b.store, offline, b.opts)
    assert {:ok, %{"events" => [_, _] = hits}} = Local.search(b.store, "mix test")
    assert Enum.all?(hits, &(&1["host_id"] == a.host))
    assert {:ok, _} = Local.delete(a.store, id, a.opts)
    assert {:ok, _} = Sync.run(a.store, a.call, a.opts)
    assert {:ok, _} = Sync.run(b.store, b.call, b.opts)
    assert {:ok, %{"events" => [_]}} = Local.search(b.store, "mix test")
    assert :ok = ShellHistory.revoke(b.host, "demo")
    assert {:error, _} = Sync.run(b.store, b.call, b.opts)
    assert {:ok, %{"events" => []}} = Local.search(b.store, "mix test")
    assert Backplane.Repo.aggregate(Record, :count) == before_count
  end
end
