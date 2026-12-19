defmodule Backplane.HostAgent.ShellHistory.EndpointTest do
  use ExUnit.Case, async: false
  alias Backplane.HostAgent.Config
  alias Backplane.HostAgent.Memory.Store
  alias Backplane.HostAgent.ShellHistory.{Endpoint, Local}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    store = start_supervised!({Store, database: Path.join(dir, "history.db"), pool_size: 1})

    opts = [
      host_id: "host-a",
      account: "demo",
      store: store,
      sync: true,
      exclude_commands: ["blocked"],
      counters: :counters.new(5, [])
    ]

    :ok = Local.init(store, opts)
    %{opts: opts}
  end

  test "history and cross-host transport require explicit opt-in" do
    doc = %{"agent" => %{"host_id" => "a"}}
    assert {:ok, %{shell_history: %{enabled: false}}} = Config.from_document(doc, "test.yaml")
    invalid = Map.put(doc, "shell_history", %{"enabled" => true, "sync" => true})
    assert {:error, :invalid_shell_history_config} = Config.from_document(invalid, "test.yaml")
    enabled = put_in(invalid, ["shell_history", "account"], "demo")

    assert {:ok, %{shell_history: %{enabled: true, sync: true, agent_search: false}}} =
             Config.from_document(enabled, "test.yaml")

    for format <- [:toml, :yaml] do
      sample = if format == :toml, do: Config.sample_toml(), else: Config.sample_yaml()

      assert {:ok, %{"shell_history" => %{"enabled" => false, "sync" => false}}} =
               Formata.decode(sample, format)
    end
  end

  test "privacy and paths are filtered before creating an outbox row", %{opts: opts, tmp_dir: dir} do
    base = %{
      "op" => "record",
      "seq" => 1,
      "session_id" => "bash-1",
      "shell" => "bash",
      "occurred_at" => System.system_time(:second),
      "command" => "mix test",
      "cwd" => Path.join(dir, "demo")
    }

    for cmd <- [
          " ls",
          "blocked arg",
          "export TEST_TOKEN=synthetic",
          "curl -u demo:synthetic",
          "cat .env"
        ] do
      assert {:error, _} = Endpoint.dispatch(Map.put(base, "command", cmd), opts)
    end

    assert {:error, :private} = Endpoint.dispatch(base, Keyword.put(opts, :exclude_dirs, [dir]))
    assert {:error, :private} = Endpoint.dispatch(Map.put(base, "private", true), opts)
    assert {:ok, %{"pending" => 0, "entries" => 0}} = Local.status(opts[:store])
    assert {:ok, %{"event_id" => id}} = Endpoint.dispatch(base, opts)
    assert {:ok, %{"event_id" => ^id}} = Endpoint.dispatch(Map.put(base, "exit_code", 1), opts)
    assert {:ok, %{"event_id" => ^id}} = Endpoint.dispatch(base, opts)

    assert {:ok, %{"events" => [%{"exit_code" => 1, "revision" => 2} = entry]}} =
             Endpoint.dispatch(%{"op" => "search", "query" => "mix"}, opts)

    assert entry["cwd"] == "demo"
    assert {:ok, %{"pending" => 1, "entries" => 1}} = Endpoint.dispatch(%{"op" => "status"}, opts)

    assert {:error, :forbidden} =
             Endpoint.dispatch(%{"op" => "agent", "task_id" => id, "query" => "mix"}, opts)
  end

  test "an approved import covers only the selected prefix and is idempotent", %{opts: opts} do
    bytes = "mix test\nexport TEST_TOKEN=synthetic\n"

    request = %{
      "op" => "import-preview",
      "shell" => "bash",
      "source_id" => "src",
      "generation" => "g1",
      "bytes" => Base.encode64(bytes),
      "boundary_bytes" => byte_size(bytes)
    }

    assert {:ok, %{"preview_id" => id}} = Endpoint.dispatch(request, opts)
    assert {:ok, %{"entries" => 0}} = Local.status(opts[:store])

    approved =
      Map.merge(request, %{
        "op" => "import",
        "preview_id" => id,
        "bytes" => Base.encode64(bytes <> "mix compile\n")
      })

    assert {:error, :preview_mismatch} =
             Endpoint.dispatch(Map.put(approved, "generation", "g2"), opts)

    assert {:ok, %{"accepted" => 1, "skipped" => 1}} = Endpoint.dispatch(approved, opts)
    assert {:ok, %{"accepted" => 0}} = Endpoint.dispatch(approved, opts)

    assert {:ok,
            %{"events" => [%{"command" => "mix test", "occurred_at" => nil, "exit_code" => nil}]}} =
             Local.search(opts[:store], "")
  end
end
