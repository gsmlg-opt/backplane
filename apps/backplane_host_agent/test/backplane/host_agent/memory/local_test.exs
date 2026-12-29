defmodule Backplane.HostAgent.Memory.LocalTest do
  use ExUnit.Case, async: false

  alias Backplane.HostAgent.Memory.{Local, Migrator, Store}
  alias Backplane.HostAgent.Memory.Migrations.{V1, V2, V3, V4, V5, V6, V7}
  alias Turso.Result

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    store = start_store!(tmp_dir)
    assert :ok = Migrator.migrate(store)
    {:ok, store: store}
  end

  test "V7 database migrates to the latest schema leaving only the new tables", %{
    tmp_dir: tmp_dir
  } do
    store = start_store!(Path.join(tmp_dir, "legacy"))

    for {mod, v} <- Enum.with_index([V1, V2, V3, V4, V5, V6, V7], 1) do
      assert {:ok, _} =
               Store.transaction(store, fn conn ->
                 Enum.each(mod.up(), fn sql -> assert {:ok, _} = Store.execute(conn, sql) end)
                 assert {:ok, _} = Store.execute(conn, "PRAGMA user_version = #{v}")
               end)
    end

    assert :ok = Migrator.migrate(store)
    assert {:ok, 9} = Migrator.current_version(store)

    assert {:ok, %Result{rows: rows}} =
             Store.query(
               store,
               "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '__turso_internal%' ORDER BY name"
             )

    assert Enum.map(rows, & &1["name"]) == ~w(local_records memory_outbox memory_sync_state)
  end

  test "queue_remember creates a pending record and one outbox row", %{store: store} do
    assert {:ok, rec} =
             Local.queue_remember(
               store,
               %{
                 "content" => "deploy runs on friday",
                 "kind" => "fact",
                 "subjects" => [%{"type" => "Service", "key" => "API"}],
                 "tags" => ["ops"],
                 "agent" => "a1"
               },
               "host-agent:k1"
             )

    assert rec["sync"] == "pending"
    assert rec["id"] == rec["local_id"]
    assert rec["kind"] == "fact"
    assert rec["status"] == "active"
    assert rec["subjects"] == [%{"type" => "service", "key" => "api"}]
    assert rec["provenance"]["writer"] == "agent"
    assert rec["provenance"]["agent"] == "a1"

    assert [%{"op" => "remember", "local_id" => lid, "payload" => payload}] =
             Local.pending_outbox(store, 10)

    assert lid == rec["local_id"]
    assert payload["request_key"] == "host-agent:k1"
    assert payload["content"] == "deploy runs on friday"
  end

  test "upsert_remote fills remote_id on the row with a matching request_key", %{store: store} do
    {:ok, rec} = Local.queue_remember(store, %{"content" => "x"}, "host-agent:k2")

    assert {:ok, synced} =
             Local.upsert_remote(store, remote(%{"id" => "r-1"}, "host-agent:k2"))

    assert synced["id"] == "r-1"
    assert synced["local_id"] == rec["local_id"]
    assert synced["sync"] == "synced"
    assert count(store, "local_records") == 1

    # second upsert by remote_id updates, not inserts
    assert {:ok, again} =
             Local.upsert_remote(store, remote(%{"id" => "r-1", "content" => "y"}, nil))

    assert again["content"] == "y"
    assert count(store, "local_records") == 1
  end

  test "upsert_remote inserts unknown remote records", %{store: store} do
    assert {:ok, r} = Local.upsert_remote(store, remote(%{"id" => "r-9"}, nil))
    assert r["id"] == "r-9"
    assert r["sync"] == "synced"
    assert {:ok, ^r} = Local.get(store, "r-9")
  end

  test "queue_forget by local_id and by remote_id", %{store: store} do
    {:ok, a} = Local.queue_remember(store, %{"content" => "a"}, "k-a")
    {:ok, b} = Local.queue_remember(store, %{"content" => "b"}, "k-b")
    {:ok, _} = Local.upsert_remote(store, remote(%{"id" => "r-b", "content" => "b"}, "k-b"))

    assert {:ok, fa} = Local.queue_forget(store, a["local_id"], "stale")
    assert fa["status"] == "forgotten"
    assert fa["forgotten_reason"] == "stale"

    assert {:ok, fb} = Local.queue_forget(store, "r-b", "wrong")
    assert fb["status"] == "forgotten"
    assert fb["local_id"] == b["local_id"]

    forgets = Enum.filter(Local.pending_outbox(store, 10), &(&1["op"] == "forget"))
    assert length(forgets) == 2
    assert Enum.all?(forgets, &Map.has_key?(&1["payload"], "reason"))

    assert {:error, :not_found} = Local.queue_forget(store, "nope", "x")
  end

  test "already forgotten adds no outbox row", %{store: store} do
    {:ok, a} = Local.queue_remember(store, %{"content" => "a"}, "k-a")
    assert {:ok, _} = Local.queue_forget(store, a["local_id"], "r")
    before = length(Local.pending_outbox(store, 10))
    assert {:ok, row} = Local.queue_forget(store, a["local_id"], "again")
    assert row["status"] == "forgotten"
    assert length(Local.pending_outbox(store, 10)) == before
  end

  test "search matches CJK, ANDs terms, hides forgotten unless include_inactive", %{store: store} do
    {:ok, a} = Local.queue_remember(store, %{"content" => "部署 在周五 完成"}, "k1")
    {:ok, _} = Local.queue_remember(store, %{"content" => "other thing", "kind" => "fact"}, "k2")

    assert [%{"id" => id}] = Local.search(store, "部署", %{})
    assert id == a["local_id"]

    assert [] = Local.search(store, "部署 missing", %{})
    assert [%{"kind" => "fact"}] = Local.search(store, "other", %{"kind" => "fact"})

    {:ok, _} = Local.queue_forget(store, a["local_id"], "r")
    assert [] = Local.search(store, "部署", %{})
    assert [_] = Local.search(store, "部署", %{"include_inactive" => true})
  end

  test "search filters by subject and agent; recent returns worklog only", %{store: store} do
    {:ok, _} =
      Local.queue_remember(
        store,
        %{
          "content" => "log entry",
          "kind" => "worklog",
          "agent" => "a1",
          "subjects" => [%{"type" => "repo", "key" => "bp"}]
        },
        "k1"
      )

    {:ok, _} = Local.queue_remember(store, %{"content" => "log entry two", "agent" => "a2"}, "k2")

    assert [_] = Local.search(store, "log", %{"subject" => "repo:bp"})
    assert [_] = Local.search(store, "log", %{"agent" => "a2"})
    assert [%{"kind" => "worklog"}] = Local.recent(store, %{})
  end

  test "single-character queries do not turn into an unfiltered offline search", %{store: store} do
    {:ok, _} = Local.queue_remember(store, %{"content" => "alpha beta 部署完成"}, "short-query")
    {:ok, _} = Local.queue_remember(store, %{"content" => "another note"}, "other-query")

    assert [] = Local.search(store, "a")
    assert [] = Local.search(store, "  部  ")
    assert [%{"content" => "alpha beta 部署完成"}] = Local.search(store, "部署")
    assert length(Local.search(store, "")) == 2
  end

  test "offline search and recent honor host and timestamp filters", %{store: store} do
    for {id, host, at} <- [
          {"old", "host-a", "2026-01-01T08:00:00+08:00"},
          {"new", "host-a", "2026-02-01T00:00:00Z"},
          {"other", "host-b", "2026-01-01T00:00:00Z"}
        ] do
      {:ok, _} =
        Local.upsert_remote(
          store,
          remote(
            %{
              "id" => id,
              "kind" => "worklog",
              "content" => "deployment note",
              "observed_at" => at,
              "provenance" => %{"host" => host, "agent" => "agent"}
            },
            nil
          )
        )
    end

    assert [%{"id" => "old"}] =
             Local.search(store, "deployment", %{
               "host" => "host-a",
               "until" => "2026-01-01T00:00:00Z"
             })

    assert [%{"id" => "new"}] =
             Local.search(store, "deployment", %{
               "host_id" => "host-a",
               "since" => "2026-01-02T00:00:00Z"
             })

    assert [%{"id" => "other"}] = Local.recent(store, %{"host" => "host-b"})

    assert_raise ArgumentError, fn ->
      Local.search(store, "deployment", %{"until" => "yesterday"})
    end
  end

  test "complete of the remember does not resurrect a locally forgotten record", %{store: store} do
    {:ok, a} = Local.queue_remember(store, %{"content" => "zombie text"}, "k-z")
    {:ok, _} = Local.queue_forget(store, a["local_id"], "nope")
    [rem | _] = Local.pending_outbox(store, 10)
    assert rem["op"] == "remember"

    assert :ok = Local.complete(store, rem["seq"], remote(%{"id" => "r-z"}, "k-z"))
    assert {:ok, rec} = Local.get(store, "r-z")
    assert rec["status"] == "forgotten"
    assert rec["forgotten_reason"] == "nope"
    assert rec["sync"] == "pending"
    assert rec["local_id"] == a["local_id"]
    assert [] = Local.search(store, "zombie", %{})
  end

  test "pull upsert does not resurrect a record with a pending forget", %{store: store} do
    {:ok, _} = Local.upsert_remote(store, remote(%{"id" => "r-p", "content" => "pulled"}, nil))
    {:ok, _} = Local.queue_forget(store, "r-p", "bye")

    assert {:ok, rec} =
             Local.upsert_remote(store, remote(%{"id" => "r-p", "content" => "pulled v2"}, nil))

    assert rec["status"] == "forgotten"
    assert rec["sync"] == "pending"
    assert rec["content"] == "pulled v2"
    assert [] = Local.search(store, "pulled", %{})
  end

  test "completing the forget accepts the remote status", %{store: store} do
    {:ok, _} = Local.upsert_remote(store, remote(%{"id" => "r-f"}, nil))
    {:ok, _} = Local.queue_forget(store, "r-f", "bye")
    [fg] = Local.pending_outbox(store, 10)

    :ok =
      Local.complete(
        store,
        fg["seq"],
        remote(%{"id" => "r-f", "status" => "forgotten", "forgotten_reason" => "bye"}, nil)
      )

    assert {:ok, %{"status" => "forgotten", "sync" => "synced"}} = Local.get(store, "r-f")
  end

  test "subject terms match only subject keys and the subject filter limits in SQL", %{
    store: store
  } do
    for n <- 1..3 do
      {:ok, _} =
        Local.queue_remember(
          store,
          %{"content" => "item #{n}", "subjects" => [%{"type" => "repo", "key" => "bp"}]},
          "k#{n}"
        )
    end

    {:ok, _} = Local.queue_remember(store, %{"content" => "plain"}, "kp")

    assert [] = Local.search(store, "type", %{})
    assert [] = Local.search(store, "key", %{})
    assert [_] = Local.search(store, "repo:bp", %{"limit" => 1})
    assert [_, _] = Local.search(store, "", %{"subject" => "Repo:BP", "limit" => 2})
    assert [] = Local.search(store, "", %{"subject" => "repo:b"})
  end

  test "search filters collector snapshots before limiting and keeps cached data", %{
    store: store
  } do
    for writer <- ~w(agent memory_agent user) do
      assert {:ok, _} =
               Local.upsert_remote(
                 store,
                 remote(
                   %{
                     "id" => "r-#{writer}",
                     "content" => "deployment instructions",
                     "provenance" => %{"writer" => writer}
                   },
                   nil
                 )
               )
    end

    assert {:ok, snapshot} =
             Local.upsert_remote(
               store,
               remote(
                 %{
                   "id" => "r-snapshot",
                   "content" => "deployment inventory",
                   "observed_at" => "2026-02-01T00:00:00Z",
                   "provenance" => %{"writer" => "host_collector"}
                 },
                 nil
               )
             )

    assert Local.search(store, "deployment", %{}) |> Enum.map(& &1["id"]) |> Enum.sort() ==
             ~w(r-agent r-memory_agent r-user)

    assert [%{"id" => id}] = Local.search(store, "deployment", %{"limit" => 1})
    refute id == snapshot["id"]
    assert {:ok, ^snapshot} = Local.get(store, snapshot["id"])
    assert snapshot["status"] == "active"
    assert snapshot["sync"] == "synced"
    assert count(store, "local_records") == 4
    assert Local.pending_outbox(store, 10) == []
  end

  test "explicit audit search includes collector snapshots and keeps other filters", %{
    store: store
  } do
    for status <- ~w(active forgotten) do
      assert {:ok, _} =
               Local.upsert_remote(
                 store,
                 remote(
                   %{
                     "id" => "r-snapshot-#{status}",
                     "kind" => "fact",
                     "content" => "deployment inventory",
                     "status" => status,
                     "subjects" => [%{"type" => "host", "key" => "nas"}],
                     "provenance" => %{"writer" => "host_collector"}
                   },
                   nil
                 )
               )
    end

    for include_inactive <- [nil, false, "true"] do
      assert Local.search(store, "deployment", %{"include_inactive" => include_inactive}) == []
    end

    audit = %{"include_inactive" => true, "kind" => "fact", "subject" => "host:nas"}

    assert Local.search(store, "deployment", audit) |> Enum.map(& &1["id"]) |> Enum.sort() ==
             ~w(r-snapshot-active r-snapshot-forgotten)

    assert [_] = Local.search(store, "deployment", Map.put(audit, "limit", 1))
    assert [] = Local.search(store, "deployment", Map.put(audit, "kind", "procedure"))
    assert [] = Local.search(store, "deployment", Map.put(audit, "subject", "host:other"))
    assert [] = Local.search(store, "unrelated", audit)
  end

  test "invalid subjects return an error", %{store: store} do
    assert {:error, :invalid_subjects} =
             Local.queue_remember(store, %{"content" => "x", "subjects" => ["bad"]}, "k")

    assert {:error, :invalid_subjects} =
             Local.upsert_remote(store, remote(%{"subjects" => [1]}, nil))
  end

  test "get returns not_found", %{store: store} do
    assert {:error, :not_found} = Local.get(store, "missing")
  end

  test "complete, fail, bump_attempt, stats and state", %{store: store} do
    {:ok, a} = Local.queue_remember(store, %{"content" => "a"}, "k-a")
    {:ok, b} = Local.queue_remember(store, %{"content" => "b"}, "k-b")
    [oa, ob] = Local.pending_outbox(store, 10)

    assert %{"outbox_pending" => 2, "outbox_failed" => 0, "local_records" => 2} =
             Local.stats(store)

    assert :ok = Local.bump_attempt(store, oa["seq"], "timeout")
    assert [%{"attempts" => 1, "last_error" => "timeout"} | _] = Local.pending_outbox(store, 10)

    assert :ok = Local.complete(store, oa["seq"], remote(%{"id" => "r-a"}, "k-a"))
    assert {:ok, %{"sync" => "synced", "id" => "r-a"}} = Local.get(store, a["local_id"])

    assert :ok = Local.fail(store, ob["seq"], "invalid kind")
    assert {:ok, %{"sync" => "failed"}} = Local.get(store, b["local_id"])
    assert [] = Local.pending_outbox(store, 10)

    stats = Local.stats(store)
    assert stats["outbox_failed"] == 1
    assert stats["outbox_pending"] == 0

    assert Local.get_state(store, "last_sync_at") == nil
    assert :ok = Local.put_state(store, "last_sync_at", "2026-01-01T00:00:00Z")
    assert :ok = Local.put_state(store, "last_sync_at", "2026-01-02T00:00:00Z")
    assert Local.get_state(store, "last_sync_at") == "2026-01-02T00:00:00Z"
    assert Local.stats(store)["last_sync_at"] == "2026-01-02T00:00:00Z"
  end

  test "stats reports the newest failed upload's error, truncated", %{store: store} do
    assert Local.stats(store)["last_failed_error"] == nil

    {:ok, _} = Local.queue_remember(store, %{"content" => "a"}, "k-a")
    {:ok, _} = Local.queue_remember(store, %{"content" => "b"}, "k-b")
    [oa, ob] = Local.pending_outbox(store, 10)

    assert :ok = Local.fail(store, oa["seq"], "invalid: kind is invalid")
    assert Local.stats(store)["last_failed_error"] == "invalid: kind is invalid"

    assert :ok = Local.fail(store, ob["seq"], String.duplicate("é", 900))
    error = Local.stats(store)["last_failed_error"]
    assert byte_size(error) <= 1_000
    assert String.valid?(error)
    assert String.ends_with?(error, "…")
  end

  test "queue_remember is idempotent on request_key", %{store: store} do
    {:ok, first} = Local.queue_remember(store, %{"content" => "once"}, "host-agent:same")
    assert {:ok, again} = Local.queue_remember(store, %{"content" => "twice"}, "host-agent:same")
    assert again["local_id"] == first["local_id"]
    assert again["content"] == "once"
    assert length(Local.pending_outbox(store, 10)) == 1
    assert count(store, "local_records") == 1
  end

  test "queue_remember keeps the configured host and caller observed_at", %{store: store} do
    {:ok, rec} =
      Local.queue_remember(
        store,
        %{"content" => "c", "observed_at" => "2026-03-04T05:06:07Z"},
        "k-h",
        host_id: "host-7"
      )

    assert rec["provenance"]["host"] == "host-7"
    assert rec["provenance"]["client"] == nil
    assert rec["provenance"]["source_event_ids"] == []
    assert rec["observed_at"] == "2026-03-04T05:06:07Z"

    assert [%{"payload" => %{"observed_at" => "2026-03-04T05:06:07Z"}}] =
             Local.pending_outbox(store, 10)

    {:ok, now_rec} = Local.queue_remember(store, %{"content" => "d"}, "k-now")
    [_, %{"payload" => payload}] = Local.pending_outbox(store, 10)
    assert payload["observed_at"] == now_rec["observed_at"]
  end

  test "pulled records keep host, client and source_event_ids", %{store: store} do
    prov = %{
      "writer" => "host_collector",
      "host" => "host-1",
      "agent" => "a",
      "client" => "client-1",
      "source_event_ids" => ["e-1", "e-2"]
    }

    {:ok, rec} = Local.upsert_remote(store, remote(%{"id" => "r-p", "provenance" => prov}, nil))
    assert rec["provenance"] == Map.merge(prov, %{"integration" => nil, "session" => nil})
    assert {:ok, ^rec} = Local.get(store, "r-p")
  end

  test "a pulled copy carrying request_key lands on the pending row before complete", %{
    store: store
  } do
    {:ok, pending} = Local.queue_remember(store, %{"content" => "p"}, "host-agent:race")
    [entry] = Local.pending_outbox(store, 10)

    {:ok, pulled} = Local.upsert_remote(store, remote(%{"id" => "r-race"}, "host-agent:race"))
    assert pulled["local_id"] == pending["local_id"]

    assert :ok =
             Local.complete(store, entry["seq"], remote(%{"id" => "r-race"}, "host-agent:race"))

    assert count(store, "local_records") == 1
    assert {:ok, %{"id" => "r-race", "sync" => "synced"}} = Local.get(store, pending["local_id"])
  end

  test "a remote_id row and a request_key row are merged into the request_key row", %{
    store: store
  } do
    # Legacy: a pull without request_key cached the remote copy as its own row.
    {:ok, pending} = Local.queue_remember(store, %{"content" => "p"}, "host-agent:legacy")
    {:ok, orphan} = Local.upsert_remote(store, remote(%{"id" => "r-legacy"}, nil))
    refute orphan["local_id"] == pending["local_id"]
    # A forget queued against the orphan row must survive the merge.
    {:ok, _} = Local.queue_forget(store, "r-legacy", "stale")
    assert count(store, "local_records") == 2

    [remember | _] = Local.pending_outbox(store, 10)

    assert :ok =
             Local.complete(
               store,
               remember["seq"],
               remote(%{"id" => "r-legacy", "content" => "p"}, "host-agent:legacy")
             )

    assert count(store, "local_records") == 1
    assert {:ok, merged} = Local.get(store, "r-legacy")
    assert merged["local_id"] == pending["local_id"]
    assert merged["status"] == "forgotten"
    assert merged["sync"] == "pending"

    assert [%{"op" => "forget", "local_id" => lid}] = Local.pending_outbox(store, 10)
    assert lid == pending["local_id"]
  end

  defp remote(attrs, request_key) do
    base = %{
      "id" => "r-0",
      "kind" => "note",
      "title" => nil,
      "content" => "x",
      "subjects" => [],
      "property" => nil,
      "tags" => [],
      "status" => "active",
      "superseded_by" => nil,
      "forgotten_reason" => nil,
      "observed_at" => "2026-01-01T00:00:00Z",
      "updated_at" => "2026-01-01T00:00:00Z",
      "provenance" => %{
        "writer" => "agent",
        "agent" => nil,
        "integration" => nil,
        "session" => nil
      }
    }

    base |> Map.merge(attrs) |> Map.put("request_key", request_key)
  end

  defp count(store, table) do
    {:ok, %Result{rows: [%{"c" => c}]}} = Store.query(store, "SELECT COUNT(*) AS c FROM #{table}")
    c
  end

  defp start_store!(dir) do
    File.mkdir_p!(dir)
    name = :"host_agent_memory_local_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Store,
       database: Path.join(dir, "#{name}.db"), name: name, pool_size: 1, busy_timeout_ms: 5_000},
      id: name
    )

    name
  end
end
