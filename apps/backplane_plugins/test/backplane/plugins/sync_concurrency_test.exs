defmodule Backplane.Plugins.SyncConcurrencyTest do
  use ExUnit.Case, async: false

  require Ecto.Query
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

  test "pause invalidates in-flight work and blocks all triggers without disabling members",
       ctx do
    sync = start_sync(ctx)
    assert_receive {:fetching_package, fetcher}, 5_000
    assert {:ok, paused} = Plugins.update_source(ctx.source, %{sync_paused: true})
    assert Plugins.get_plugin(ctx.previous.plugin_id).enabled
    assert {:error, :source_paused} = Plugins.sync_source(paused.id)

    assert {:error, :source_paused} =
             Plugins.import_files(package("direct"), %{identity: ctx.identity})

    assert {:error, :source_paused} = Plugins.sync_source(paused.id, trigger: :scheduled)
    assert {:ok, _} = Plugins.update_source(paused, %{sync_paused: false})
    send(fetcher, {:finish_fetch, {:error, :not_authorized}})
    assert {:error, :source_changed} = Task.await(sync)
    refute Plugins.get_source(ctx.source.id).last_attempt_at
  end

  test "expired owner cannot finalize after a replacement completes", ctx do
    first = start_sync(ctx)
    assert_receive {:fetching_package, old}, 5_000

    assert {1, _} =
             Repo.update_all(
               Ecto.Query.from(r in Backplane.Plugins.Sync.Run,
                 where: r.source_id == ^ctx.source.id and r.status == "running"
               ),
               set: [lease_until: DateTime.add(DateTime.utc_now(), -60)]
             )

    second = start_sync(ctx)
    assert_receive {:fetching_package, new}, 5_000
    send(new, {:finish_fetch, {:ok, "newer", package("newer")}})
    assert {:ok, %{source: current}} = Task.await(second)
    send(old, {:finish_fetch, {:ok, "older", package("older")}})
    assert {:error, :sync_superseded} = Task.await(first)
    assert Plugins.get_source(ctx.source.id) == current
    assert {:ok, selected} = Plugins.resolve(ctx.previous.plugin_id)
    assert Plugins.get_release(selected.release_id).source_commit == "newer"
  end

  test "duplicate scheduled runs are skipped and manual wait is bounded", ctx do
    first = start_sync(ctx, trigger: :scheduled)
    assert_receive {:fetching_package, fetcher}, 5_000
    assert {:error, :sync_busy} = Task.await(start_sync(ctx, trigger: :scheduled))
    assert {:error, :sync_busy} = Task.await(start_sync(ctx, wait_timeout: 10))
    send(fetcher, {:finish_fetch, {:ok, "first", package("first")}})
    assert {:ok, _} = Task.await(first)
    assert {:error, :not_due} = Task.await(start_sync(ctx, trigger: :scheduled))
    refute_received {:fetching_package, _}
  end

  test "timed out work stops its fetcher and retains previous content", ctx do
    first = start_sync(ctx, sync_timeout: 500)
    assert_receive {:fetching_package, fetcher}, 5_000
    ref = Process.monitor(fetcher)
    assert {:error, :sync_timeout} = Task.await(first)
    assert_receive {:DOWN, ^ref, :process, ^fetcher, _}, 2_000

    assert %{status: "failed", failure_count: 1, next_retry_at: %DateTime{}} =
             Plugins.get_source(ctx.source.id)

    assert Plugins.get_release(ctx.previous.id)
    refute first_plugin(ctx)
  end

  test "a single repository timeout is isolated and reported at its original index", ctx do
    sync = start_sync(ctx, repository_timeout: 500)
    assert_receive {:fetching_package, fetcher}, 5_000
    ref = Process.monitor(fetcher)
    assert {:ok, %{releases: [release], diagnostics: [error]}} = Task.await(sync)
    assert_receive {:DOWN, ^ref, :process, ^fetcher, _}, 2_000
    assert error["message"] == "repository_timeout"
    assert error["entry"] == "entry:1"
    assert release.plugin_id == first_plugin(ctx).id
    assert Plugins.get_release(ctx.previous.id)
  end

  test "the shared run cap gates different sources and expired jobs cannot renew", ctx do
    alias Backplane.Plugins.Sync.Run
    previous = Application.get_env(:backplane_plugins, :sync_concurrency)
    Application.put_env(:backplane_plugins, :sync_concurrency, 1)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:backplane_plugins, :sync_concurrency, previous),
        else: Application.delete_env(:backplane_plugins, :sync_concurrency)
    end)

    {:ok, other} = Plugins.create_source(%{name: "another source", url: ctx.source.url})
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Plugins.delete_source(other) end) end)

    assert {:ok, {first, _}} = Run.claim(ctx.source.id, :manual)
    assert {:ok, :updated} = Run.renew(first)
    assert {:error, :sync_busy} = Run.claim(other.id, :scheduled)

    assert {1, _} =
             Repo.update_all(Ecto.Query.from(r in Run, where: r.id == ^first.id),
               set: [lease_until: DateTime.add(DateTime.utc_now(), -60)]
             )

    assert {:error, :sync_superseded} = Run.renew(first)
    assert {:ok, {second, _}} = Run.claim(other.id, :scheduled)
    assert second.trigger == "scheduled"
    refute second.id == first.id
  end

  test "a blocked Git fetch releases the sole connection, including across caller exit", ctx do
    # Deliberately avoid Sandbox.unboxed_run here. Its outer checkout can mask
    # both the production problem and its fix.
    pool = start_supervised!({Repo, name: nil, pool: DBConnection.ConnectionPool, pool_size: 1})
    controller = self()

    caller =
      spawn(fn ->
        Repo.put_dynamic_repo(pool)

        {:ok, task} =
          Backplane.Plugins.Sync.start(ctx.source.id,
            adapter: BlockingGit,
            controller: controller
          )

        send(controller, {:sync_worker, task.pid})
        Task.await(task, :infinity)
      end)

    assert_receive {:sync_worker, worker}, 5_000
    monitor = Process.monitor(worker)
    assert_receive {:fetching_package, fetcher}, 5_000
    Repo.put_dynamic_repo(pool)
    assert %{rows: [[1]]} = Repo.query!("SELECT 1", [], timeout: 500)
    Process.exit(caller, :kill)
    assert {:ok, %{name: "edited"}} = Plugins.update_source(ctx.source, %{name: "edited"})
    send(fetcher, {:finish_fetch, {:ok, "old", package("old")}})
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 5_000
    refute first_plugin(ctx)
    assert [%{status: "superseded"}] = Backplane.Plugins.Sync.Run.history(ctx.source.id)
  end

  defp first_plugin(ctx), do: Repo.get_by(Plugin, identity: "source:#{ctx.source.id}/first")

  defp start_sync(ctx, opts \\ []) do
    controller = self()

    db_task(ctx, fn ->
      send(controller, {:starting_sync, self()})

      Plugins.sync_source(
        ctx.source.id,
        Keyword.merge(opts, adapter: BlockingGit, controller: controller)
      )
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
