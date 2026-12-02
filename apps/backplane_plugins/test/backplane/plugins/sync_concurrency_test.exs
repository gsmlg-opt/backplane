defmodule Backplane.Plugins.SyncConcurrencyTest do
  use ExUnit.Case, async: false

  alias Backplane.{Plugins, Repo}
  alias Backplane.Plugins.Plugin
  alias Ecto.Adapters.SQL.Sandbox

  defmodule BlockingGit do
    def snapshot("https://github.com/fixture/catalog", _ref, _opts) do
      marketplace = %{
        "name" => "fixture",
        "plugins" => [
          %{"name" => "first", "source" => %{"source" => "github", "repo" => "fixture/first"}},
          %{"name" => "example", "source" => %{"source" => "github", "repo" => "fixture/example"}}
        ]
      }

      {:ok, "index-commit",
       %{".agents/plugins/marketplace.json" => Formata.JSON.encode!(marketplace)}}
    end

    def snapshot("https://github.com/fixture/first", _ref, _opts) do
      {:ok, "first-commit",
       %{
         "plugin.json" =>
           ~s({"$schema":"https://agent-plugins.org/schemas/1.0.0/plugin.schema.json","name":"first"})
       }}
    end

    def snapshot("https://github.com/fixture/example", _ref, opts) do
      send(Keyword.fetch!(opts, :controller), {:fetching_package, self()})

      receive do
        {:finish_fetch, result} -> result
      after
        10_000 -> raise "timed out waiting for test to finish the Git fetch"
      end
    end
  end

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)

    {:ok, source} =
      Plugins.create_source(%{
        name: "sync-concurrency-#{Ecto.UUID.generate()}",
        url: "https://github.com/fixture/catalog",
        kind: "marketplace",
        auto_publish: true
      })

    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Plugins.delete_source(source) end) end)
    identity = "source:#{source.id}/example"

    {:ok, previous} =
      Plugins.import_files(package("previous"), %{source_id: source.id, identity: identity})

    %{
      source: source,
      previous: previous,
      identity: identity,
      supervisor: start_supervised!(Task.Supervisor)
    }
  end

  test "deleting a source while its Git fetch is in flight removes its plugins immediately",
       ctx do
    sync = start_sync(ctx)
    assert_receive {:fetching_package, fetcher}, 5_000

    refute first_plugin(ctx)
    assert {:ok, _} = Task.await(db_task(ctx, fn -> Plugins.delete_source(ctx.source) end), 3_000)
    refute Plugins.get_source(ctx.source.id)
    refute Plugins.get_plugin(ctx.previous.plugin_id)

    send(fetcher, {:finish_fetch, {:ok, "new-commit", package("new")}})
    assert {:error, :not_found} = Task.await(sync)
    refute first_plugin(ctx)
    refute Repo.get_by(Plugin, identity: ctx.identity)
    refute Plugins.get_release(ctx.previous.id)
  end

  test "disabling a source while fetching disables existing plugins and discards the fetched update",
       ctx do
    sync = start_sync(ctx)
    assert_receive {:fetching_package, fetcher}, 5_000

    refute first_plugin(ctx)
    disable = db_task(ctx, fn -> Plugins.update_source(ctx.source, %{enabled: false}) end)
    assert {:ok, %{enabled: false}} = Task.await(disable, 3_000)
    refute Plugins.get_plugin(ctx.previous.plugin_id).enabled

    send(fetcher, {:finish_fetch, {:ok, "new-commit", package("new")}})
    assert {:error, :source_disabled} = Task.await(sync)
    refute first_plugin(ctx)
    source = Plugins.get_source(ctx.source.id)
    refute source.enabled
    assert is_nil(source.last_success_at)
    assert is_nil(source.source_commit)
    refute Plugins.get_plugin(ctx.previous.plugin_id).enabled
    assert Enum.map(Plugins.list_releases(ctx.previous.plugin_id), & &1.id) == [ctx.previous.id]
  end

  test "re-enabling a source invalidates the fetch started before it was disabled", ctx do
    sync = start_sync(ctx)
    assert_receive {:fetching_package, fetcher}, 5_000
    refute first_plugin(ctx)

    edit =
      db_task(ctx, fn ->
        {:ok, paused} = Plugins.update_source(ctx.source, %{enabled: false})
        Plugins.update_source(paused, %{enabled: true})
      end)

    assert {:ok, %{enabled: true}} = Task.await(edit, 3_000)
    send(fetcher, {:finish_fetch, {:ok, "new-commit", package("new")}})
    assert {:error, :source_changed} = Task.await(sync)

    assert %{enabled: true, source_commit: nil, last_success_at: nil} =
             Plugins.get_source(ctx.source.id)

    refute first_plugin(ctx)
    refute Plugins.get_plugin(ctx.previous.plugin_id).enabled
    assert Enum.map(Plugins.list_releases(ctx.previous.plugin_id), & &1.id) == [ctx.previous.id]
  end

  test "two synchronizations of the same source fetch sequentially", ctx do
    first = start_sync(ctx)
    assert_receive {:fetching_package, first_fetcher}, 5_000
    second = start_sync(ctx)
    second_pid = second.pid
    assert_receive {:starting_sync, ^second_pid}, 5_000
    refute_receive {:fetching_package, _}, 250

    send(first_fetcher, {:finish_fetch, {:ok, "first-version", package("first")}})
    assert {:ok, %{diagnostics: []}} = Task.await(first)
    assert_receive {:fetching_package, second_fetcher}, 5_000
    send(second_fetcher, {:finish_fetch, {:ok, "second-version", package("second")}})
    assert {:ok, %{diagnostics: []}} = Task.await(second)

    assert {:ok, selected} = Plugins.resolve(ctx.previous.plugin_id)
    assert Plugins.get_release(selected.release_id).source_commit == "second-version"
  end

  defp first_plugin(ctx), do: Repo.get_by(Plugin, identity: "source:#{ctx.source.id}/first")

  defp start_sync(ctx) do
    controller = self()

    db_task(ctx, fn ->
      send(controller, {:starting_sync, self()})
      Plugins.sync_source(ctx.source.id, adapter: BlockingGit, controller: controller)
    end)
  end

  defp db_task(ctx, fun) do
    Task.Supervisor.async_nolink(ctx.supervisor, fn -> Sandbox.unboxed_run(Repo, fun) end)
  end

  defp package(content) do
    %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "$schema" => Backplane.PluginProtocol.Manifest.schema(),
          "name" => "example"
        }),
      "assets/content.txt" => content
    }
  end
end
