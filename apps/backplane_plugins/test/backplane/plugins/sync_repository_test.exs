defmodule Backplane.Plugins.SyncRepositoryTest do
  use BackplanePlugins.DataCase, async: false
  alias Backplane.{Plugins, Repo}
  alias Backplane.Plugins.Plugin

  defmodule Adapter do
    def snapshot(url, ref, opts) do
      send(opts[:observer], {:snapshot, url, ref, opts[:credential_name], opts[:proxy_url]})
      opts[:snapshot].(url, ref)
    end
  end

  @parent "https://example.test/team/catalog"
  @other "https://example.test/team/other"
  @public "https://elsewhere.test/open/plugin"

  test "credential mappings are validated and empty JSON removes child authorization" do
    for invalid <- [
          %{"https://me:secret@example.test/team/repo" => "name"},
          %{"https://example.test/team/repo" => ""},
          %{"https://example.test/team/repo" => %{"key" => "name"}},
          "broken",
          "[]"
        ] do
      assert {:error, changeset} =
               Plugins.create_source(%{
                 name: "map",
                 url: @parent,
                 repository_credentials: invalid
               })

      assert changeset.errors[:repository_credentials]
    end

    assert {:ok, source} =
             Plugins.create_source(%{
               name: "map",
               url: @parent,
               repository_credentials: Formata.JSON.encode!(%{@other => "allowed"})
             })

    assert source.repository_credentials[@other] == "allowed"

    assert {:ok, %{repository_credentials: empty}} =
             Plugins.update_source(source, %{repository_credentials: ""})

    assert empty == %{}
  end

  test "an unchanged catalog rechecks child HEAD, retries partial failures and scopes credentials" do
    proxy =
      Repo.insert!(%Backplane.OutboundProxies{
        name: "catalog-egress",
        url: "http://127.0.0.1:8080"
      })

    {:ok, source} =
      Plugins.create_source(%{
        name: "catalog",
        kind: "marketplace",
        url: @parent,
        credential_name: "parent",
        outbound_proxy_id: proxy.id,
        repository_credentials: %{@other => "allowed"},
        auto_publish: true
      })

    entries = [entry("one", @other), entry("two", @public)]

    first = fn
      @parent, "HEAD" -> index(entries)
      @other, "HEAD" -> package("one", "child-1")
      @public, "HEAD" -> {:error, {:private_error, "sensitive detail"}}
    end

    assert {:ok, %{releases: [one], diagnostics: [error], source: partial}} = sync(source, first)
    assert partial.status == "partial"
    assert partial.last_success_at == nil
    assert error == %{"entry" => "entry:1", "code" => "sync_failed", "message" => "sync_failed"}
    url = proxy.url
    assert_received {:snapshot, @parent, "HEAD", "parent", ^url}
    assert_received {:snapshot, @other, "HEAD", "allowed", ^url}
    assert_received {:snapshot, @public, "HEAD", nil, ^url}

    second = fn
      @parent, "HEAD" -> index(entries)
      @other, "HEAD" -> package("one", "child-2")
      @public, "HEAD" -> package("two", "public-1")
    end

    assert {:ok, %{releases: [newer, other], diagnostics: [], source: synced}} =
             sync(source, second)

    assert newer.id != one.id
    assert newer.plugin_id == one.plugin_id
    assert other.published_at
    assert synced.source_commit == partial.source_commit
    assert synced.failure_count == 0
    assert synced.next_retry_at == nil
    assert synced.last_success_at

    {:ok, updated} = Plugins.update_source(source, %{repository_credentials: %{}})
    assert {:ok, %{releases: [_, _]}} = sync(updated, second)
    assert_received {:snapshot, @other, "HEAD", nil, ^url}
  end

  test "same-host private children never receive parent authorization and failures stay isolated" do
    {:ok, source} =
      Plugins.create_source(%{
        name: "catalog",
        kind: "marketplace",
        url: @parent,
        credential_name: "parent"
      })

    snapshot = fn
      @parent, "HEAD" -> index([entry("one", @other), entry("two", @public)])
      @other, "HEAD" -> {:error, :unauthorized}
      @public, "HEAD" -> package("two", "commit")
    end

    assert {:ok, %{releases: [two], diagnostics: [%{"message" => "unauthorized"}]}} =
             sync(source, snapshot)

    assert two.manifest["name"] == "two"
    assert_received {:snapshot, @other, "HEAD", nil, nil}
  end

  test "database entry failures roll back to the savepoint without leaving a partial plugin" do
    {:ok, source} = Plugins.create_source(%{name: "catalog", kind: "marketplace", url: @parent})

    snapshot = fn
      @parent, "HEAD" -> index([entry("bad", @other), entry("good", @public)])
      # PostgreSQL rejects an embedded NUL in a text column after plugin creation.
      @other, "HEAD" -> package("bad", "invalid" <> <<0>>)
      @public, "HEAD" -> package("good", "commit")
    end

    assert {:ok, %{releases: [release], diagnostics: [%{"entry" => "entry:0"}]}} =
             sync(source, snapshot)

    assert release.manifest["name"] == "good"
    refute Repo.get_by(Plugin, identity: "source:#{source.id}/bad")
  end

  test "the run budget covers the entire catalog and prevents any partial publication" do
    {:ok, source} = Plugins.create_source(%{name: "catalog", kind: "marketplace", url: @parent})

    snapshot = fn
      @parent, "HEAD" -> index([entry("one", @other), entry("two", @public)])
      @other, "HEAD" -> package("one", "child")
      @public, "HEAD" -> package("two", "public")
    end

    assert {:error, :sync_too_large} = sync(source, snapshot, max_sync_files: 3)
    assert %{status: "failed"} = Plugins.get_source(source.id)
    refute Repo.get_by(Plugin, source_id: source.id)
  end

  test "repository workers obey the configured limit and results retain their original order" do
    {:ok, source} = Plugins.create_source(%{name: "catalog", kind: "marketplace", url: @parent})
    observer = self()

    snapshot = fn
      @parent, "HEAD" ->
        index([entry("first", @other), entry("last", @public)])

      url, "HEAD" ->
        send(observer, {:waiting, url, self()})

        receive do
          :go -> package(if(url == @other, do: "first", else: "last"), "commit")
        end
    end

    task = Task.async(fn -> sync(source, snapshot, repository_concurrency: 1) end)
    assert_receive {:waiting, @other, first}, 3_000
    refute_receive {:waiting, @public, _}, 100
    send(first, :go)
    assert_receive {:waiting, @public, second}, 3_000
    send(second, :go)
    assert {:ok, %{releases: releases}} = Task.await(task)
    assert Enum.map(releases, & &1.manifest["name"]) == ["first", "last"]
  end

  defp sync(source, snapshot, opts \\ []) do
    Plugins.sync_source(
      source.id,
      [adapter: Adapter, observer: self(), snapshot: snapshot] ++ opts
    )
  end

  defp entry(name, url),
    do: %{"name" => name, "source" => %{"source" => "git", "url" => url}}

  defp index(entries) do
    body = Formata.JSON.encode!(%{"name" => "fixture", "plugins" => entries})
    {:ok, "catalog", %{".agents/plugins/marketplace.json" => body}}
  end

  defp package(name, commit) do
    body =
      Formata.JSON.encode!(%{
        "$schema" => Backplane.PluginProtocol.Manifest.schema(),
        "name" => name
      })

    {:ok, commit, %{"plugin.json" => body, "assets/content" => "ok"}}
  end
end
