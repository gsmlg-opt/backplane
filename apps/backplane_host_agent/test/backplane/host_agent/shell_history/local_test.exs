defmodule Backplane.HostAgent.ShellHistory.LocalTest do
  use ExUnit.Case, async: false

  alias Backplane.HostAgent.Memory.Store
  alias Backplane.HostAgent.ShellHistory.Local

  @moduletag :tmp_dir
  @now 1_800_000_000

  setup %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "history.db")
    store = start_supervised!({Store, database: path, pool_size: 1})
    assert :ok = Local.init(store, host_id: "host-a", account: "alice")
    %{store: store, path: path}
  end

  test "schema is independent, idempotent, and bound to the local account", %{
    store: store,
    tmp_dir: dir
  } do
    assert :ok = Local.init(store, host_id: "host-a", account: "alice")
    assert {:error, :identity_mismatch} = Local.init(store, host_id: "host-a", account: "bob")
    assert {:error, :identity_mismatch} = Local.init(store, host_id: "host-b", account: "alice")

    tables =
      rows(store, "SELECT name FROM sqlite_master WHERE type = 'table'") |> Enum.map(& &1["name"])

    refute "local_records" in tables
    refute "memory_outbox" in tables

    other =
      start_supervised!(
        {Store, id: :other_store, database: Path.join(dir, "memory.db"), pool_size: 1}
      )

    assert {:ok, _} = Store.execute(other, "CREATE TABLE local_records (content TEXT)")
    assert {:ok, _} = Store.execute(other, "INSERT INTO local_records VALUES ('ordinary memory')")

    assert {:error, :not_history_database} =
             Local.init(other, host_id: "host-a", account: "alice")

    assert [%{"content" => "ordinary memory"}] = rows(other, "SELECT * FROM local_records")
    assert [] = rows(other, "SELECT name FROM sqlite_master WHERE name LIKE 'shell_history_%'")
  end

  test "a pre-release mirror without a read deadline resumes its cursor but remains hidden", %{
    store: store
  } do
    assert {:ok, grant} = Local.authorize(store, grant(), now: @now)

    assert {:ok, _} =
             Local.apply_page(store, page([event(1, %{"host_id" => "host-b"})], 1), grant,
               now: @now
             )

    assert {:ok, _} =
             Store.execute(
               store,
               "ALTER TABLE shell_history_state RENAME COLUMN mirror_expires_at TO mirror_ready"
             )

    assert {:ok, _} = Store.execute(store, "UPDATE shell_history_state SET mirror_ready = 1")
    assert :ok = Local.init(store, host_id: "host-a", account: "alice", sync: true)

    assert {:ok, %{"sync_cursor" => 1, "remote_available" => false, "events" => []}} =
             Local.search(store, "", %{}, now: @now)

    assert {:ok, context} = Local.status(store, now: @now)
    assert {:ok, _} = Local.apply_page(store, page([], 1), context, now: @now)

    assert {:ok, %{"remote_available" => true, "events" => [_]}} =
             Local.search(store, "", %{}, now: @now)
  end

  test "events and their revisions survive reopening the database", %{store: store, path: path} do
    assert {:ok, _} =
             Local.record(store, event(1, %{"revision" => 2, "exit_code" => 0}), now: @now)

    assert {:ok, %{"revision" => 2}} = Local.record(store, event(1), now: @now)
    assert {:ok, _} = Local.record(store, event(2), now: @now)
    assert :ok = stop_supervised(Store)
    reopened = start_supervised!({Store, database: path, pool_size: 1})
    assert :ok = Local.init(reopened, host_id: "host-a", account: "alice")

    assert {:ok, %{"events" => [first, second]}} =
             Local.search(reopened, "git status", %{}, now: @now)

    assert first["event_id"] == id(1)
    assert first["revision"] == 2
    assert first["exit_code"] == 0
    assert second["event_id"] == id(2)
  end

  test "pending revisions survive reopening without being minted again", %{
    store: store,
    path: path
  } do
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)

    assert {:ok, _} =
             Local.record(store, event(1, %{"revision" => 2, "exit_code" => 0}),
               sync: true,
               now: @now
             )

    assert :ok = stop_supervised(Store)
    reopened = start_supervised!({Store, database: path, pool_size: 1})
    assert :ok = Local.init(reopened, host_id: "host-a", account: "alice")
    assert {:ok, context} = Local.authorize(reopened, grant(), now: @now)

    assert {:ok, [%{"event_id" => event_id, "revision" => 2}]} =
             Local.pending(reopened, context, 50, now: @now)

    assert event_id == id(1)
    assert {:ok, %{"entries" => 1, "pending" => 1}} = Local.status(reopened, now: @now)
  end

  test "parallel terminals and duplicate deliveries converge to their own identities", %{
    store: store
  } do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)

    inputs =
      Enum.flat_map(1..5, fn n ->
        [event(n), event(n, %{"revision" => 2, "exit_code" => 0}), event(n)]
      end)

    results =
      Task.async_stream(inputs, fn input -> Local.record(store, input, sync: true, now: @now) end,
        max_concurrency: 4
      )
      |> Enum.to_list()

    assert Enum.all?(results, &match?({:ok, {:ok, _}}, &1))
    assert {:ok, pending} = Local.pending(store, context, 50, now: @now)
    assert length(pending) == 5
    assert Enum.all?(pending, &(&1["revision"] == 2))
    assert {:ok, %{"entries" => 5}} = Local.status(store, now: @now)
  end

  test "literal matching preserves punctuation, case, and exact filters", %{store: store} do
    assert {:ok, _} =
             Local.record(
               store,
               event(1, %{
                 "command" => "rg -n 'Foo_%' src",
                 "cwd" => "/work/A",
                 "repo" => "A",
                 "exit_code" => 0
               }),
               now: @now
             )

    assert {:ok, _} =
             Local.record(
               store,
               event(2, %{"command" => "rg -n 'foo' src", "occurred_at" => nil}),
               now: @now
             )

    assert {:ok, %{"events" => [match]}} =
             Local.search(
               store,
               "Foo_%",
               %{
                 "host_id" => "host-a",
                 "shell" => "bash",
                 "cwd" => "/work/A",
                 "repo" => "A",
                 "exit_code" => 0,
                 "since" => @now,
                 "until" => @now
               },
               now: @now
             )

    assert match["event_id"] == id(1)
    assert {:ok, %{"events" => []}} = Local.search(store, "FOO", %{}, now: @now)
    assert {:ok, %{"events" => []}} = Local.search(store, "", %{"cwd" => "/work/a"}, now: @now)
    assert {:ok, %{"events" => [_]}} = Local.search(store, "", %{"since" => @now}, now: @now)
    assert {:error, :invalid_search} = Local.search(store, "", %{"unknown" => "value"}, now: @now)
  end

  test "keyset pages use time, host, and ID with unknown execution times last", %{store: store} do
    for n <- 1..3, do: assert({:ok, _} = Local.record(store, event(n), now: @now))
    assert {:ok, _} = Local.record(store, event(4, %{"occurred_at" => nil}), now: @now)

    assert {:ok, %{"events" => [a, b], "next_cursor" => cursor}} =
             Local.search(store, "", %{"limit" => 2}, now: @now)

    assert [a["event_id"], b["event_id"]] == [id(1), id(2)]
    assert cursor == %{"occurred_at" => @now, "host_id" => "host-a", "event_id" => id(2)}

    assert {:ok, %{"events" => [c, d], "next_cursor" => nil}} =
             Local.search(store, "", %{"limit" => 2, "cursor" => cursor}, now: @now)

    assert [c["event_id"], d["event_id"]] == [id(3), id(4)]
    assert d["occurred_at"] == nil

    assert {:ok, %{"events" => []}} =
             Local.search(
               store,
               "",
               %{"cursor" => %{"occurred_at" => nil, "host_id" => "host-a", "event_id" => id(4)}},
               now: @now
             )

    assert {:error, :invalid_search} =
             Local.search(store, "", %{"cursor" => %{"occurred_at" => @now}}, now: @now)
  end

  test "rejects foreign origin and malformed events and does not persist unknown fields", %{
    store: store
  } do
    assert {:error, :invalid_event} =
             Local.record(store, event(1, %{"host_id" => "host-b"}), now: @now)

    assert {:error, :invalid_event} = Local.record(store, event(1, %{"revision" => 0}), now: @now)

    assert {:error, :invalid_event_id} =
             Local.record(store, event(1, %{"event_id" => "invalid"}), now: @now)

    assert {:error, :invalid_event} =
             Local.record(store, event(1, %{"source" => "agent"}), now: @now)

    assert {:ok, accepted} =
             Local.record(
               store,
               event(1, %{"stdout" => "excluded output", "raw" => "excluded original"}),
               now: @now
             )

    refute Map.has_key?(accepted, "stdout")
    refute Map.has_key?(accepted, "raw")
    assert [row] = rows(store, "SELECT payload FROM shell_history_events")
    refute row["payload"] =~ "excluded"
  end

  test "local-only events never join the queue when sharing is later enabled", %{store: store} do
    assert {:ok, _} = Local.record(store, event(1), sync: false, now: @now)
    assert {:ok, _} = Local.record(store, event(2), sync: true, now: @now)
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    assert {:ok, _} = Local.record(store, event(1, %{"revision" => 2}), sync: true, now: @now)
    assert {:ok, [pending]} = Local.pending(store, context, 50, now: @now)
    assert pending["event_id"] == id(2)
  end

  test "outbox coalesces completion and a stale ACK cannot discard its newer revision", %{
    store: store
  } do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    assert {:ok, start} = Local.record(store, event(1), sync: true, now: @now)

    assert {:ok, finish} =
             Local.record(
               store,
               event(1, %{"revision" => 2, "duration_ms" => 42, "exit_code" => 0}),
               sync: true,
               now: @now
             )

    assert {:ok, %{"revision" => 2}} = Local.record(store, event(1), sync: true, now: @now)

    assert {:ok, 1} =
             Local.acknowledge(store, [ack(start, "accepted")], [start], context, now: @now)

    assert {:ok, [^finish]} = Local.pending(store, context, 50, now: @now)

    assert {:error, :revision_conflict} =
             Local.record(store, event(1, %{"revision" => 2, "command" => "different"}),
               sync: true,
               now: @now
             )

    assert {:ok, 1} =
             Local.acknowledge(store, [ack(finish, "duplicate")], [finish], context, now: @now)

    assert {:ok, []} = Local.pending(store, context, 50, now: @now)
  end

  test "malformed ACK batches are atomic and do not lose pending events", %{store: store} do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    assert {:ok, first} = Local.record(store, event(1), sync: true, now: @now)
    assert {:ok, second} = Local.record(store, event(2), sync: true, now: @now)

    assert {:error, :invalid_ack} =
             Local.acknowledge(
               store,
               [ack(first, "accepted"), ack(event(3), "accepted")],
               [first, second],
               context,
               now: @now
             )

    assert {:ok, [_, _]} = Local.pending(store, context, 50, now: @now)

    assert {:error, :invalid_ack} =
             Local.acknowledge(
               store,
               [ack(first, "accepted"), ack(first, "rejected")],
               [first, second],
               context,
               now: @now
             )
  end

  test "permanent server rejection is visible and counted once", %{store: store} do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    assert {:ok, sent} = Local.record(store, event(1), sync: true, now: @now)
    rejected = [ack(sent, "rejected")]
    assert {:ok, 1} = Local.acknowledge(store, rejected, [sent], context, now: @now)
    assert {:ok, 1} = Local.acknowledge(store, rejected, [sent], context, now: @now)
    assert {:ok, %{"pending" => 0, "sync_rejected" => 1}} = Local.status(store, now: @now)
    assert {:ok, %{"events" => [_]}} = Local.search(store, "", %{}, now: @now)
  end

  test "enabling sync cannot export a local-only deletion or an unknown identity", %{store: store} do
    assert {:ok, _} = Local.record(store, event(1), sync: false, now: @now)
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    assert {:ok, _} = Local.delete(store, id(1), sync: true, now: @now)
    assert {:ok, _} = Local.delete(store, id(2), sync: true, now: @now)
    assert {:ok, []} = Local.pending(store, context, 50, now: @now)
    assert {:error, :deleted} = Local.record(store, event(1), sync: true, now: @now)
  end

  test "an origin can still delete a previously shared event after renewing its grant", %{
    store: store
  } do
    assert {:ok, old} = Local.authorize(store, grant(), now: @now)
    assert {:ok, sent} = Local.record(store, event(1), sync: true, now: @now)
    assert {:ok, 1} = Local.acknowledge(store, [ack(sent, "accepted")], [sent], old, now: @now)
    assert {:ok, current} = Local.authorize(store, grant(%{"generation" => 2}), now: @now)
    assert {:ok, deletion} = Local.delete(store, id(1), sync: true, now: @now)
    assert {:ok, [^deletion]} = Local.pending(store, current, 50, now: @now)
  end

  test "explicit local deletion strips content and prevents every later revision", %{store: store} do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)
    assert {:ok, tombstone} = Local.delete(store, id(1), now: @now)

    assert tombstone == %{
             "event_id" => id(1),
             "host_id" => "host-a",
             "revision" => 2,
             "deleted" => true
           }

    assert {:ok, ^tombstone} = Local.delete(store, id(1), now: @now)

    assert {:error, :deleted} =
             Local.record(store, event(1, %{"revision" => 3}), sync: true, now: @now)

    assert {:ok, [^tombstone]} = Local.pending(store, context, 50, now: @now)
    assert {:ok, %{"events" => []}} = Local.search(store, "", %{}, now: @now)

    assert [%{"command" => nil, "cwd" => nil, "repo" => nil}] =
             rows(store, "SELECT command, cwd, repo FROM shell_history_events")
  end

  test "remote deletion ACK dominates an in-flight local completion", %{store: store} do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    assert {:ok, start} = Local.record(store, event(1), sync: true, now: @now)
    assert {:ok, _} = Local.record(store, event(1, %{"revision" => 2}), sync: true, now: @now)

    assert {:ok, 1} =
             Local.acknowledge(store, [ack(start, "deleted")], [start], context, now: @now)

    assert {:ok, []} = Local.pending(store, context, 50, now: @now)
    assert {:error, :deleted} = Local.record(store, event(1, %{"revision" => 3}), now: @now)
  end

  test "pulled events never upload and tombstones dominate higher active revisions", %{
    store: store
  } do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    remote = event(1, %{"host_id" => "host-b", "revision" => 7})
    assert {:ok, context} = Local.apply_page(store, page([remote], 1), context, now: @now)
    assert {:ok, []} = Local.pending(store, context, 50, now: @now)
    assert {:ok, %{"events" => [_]}} = Local.search(store, "git", %{}, now: @now)

    deleted = %{"host_id" => "host-b", "event_id" => id(1), "revision" => 1, "deleted" => true}
    assert {:ok, context} = Local.apply_page(store, page([deleted], 2), context, now: @now)

    assert {:ok, _} =
             Local.apply_page(store, page([Map.put(remote, "revision", 99)], 3), context,
               now: @now
             )

    assert {:ok, %{"events" => []}} = Local.search(store, "", %{}, now: @now)

    assert [%{"deleted" => 1, "revision" => 7, "command" => nil}] =
             rows(store, "SELECT deleted, revision, command FROM shell_history_events")
  end

  test "a malformed item rolls back an entire pulled page and its cursor", %{store: store} do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)

    events = [
      event(1, %{"host_id" => "host-b"}),
      event(2, %{"host_id" => "host-b", "revision" => 0})
    ]

    assert {:error, :invalid_event} = Local.apply_page(store, page(events, 2), context, now: @now)
    assert rows(store, "SELECT * FROM shell_history_events") == []
    assert {:ok, %{"cursor" => 0}} = Local.status(store, now: @now)

    assert {:error, :invalid_cursor} =
             Local.apply_page(store, page([hd(events)], 0), context, now: @now)
  end

  test "cursor replay is idempotent and an overlapping future page is rejected", %{store: store} do
    assert {:ok, first} = Local.authorize(store, grant(), now: @now)
    remote = event(1, %{"host_id" => "host-b"})
    assert {:ok, current} = Local.apply_page(store, page([remote], 1), first, now: @now)
    assert {:ok, ^current} = Local.apply_page(store, page([remote], 1), first, now: @now)

    assert {:error, :stale_page} =
             Local.apply_page(store, page([event(2, %{"host_id" => "host-b"})], 2), first,
               now: @now
             )

    assert {:error, :invalid_cursor} = Local.apply_page(store, page([], 0), current, now: @now)
    assert {:ok, %{"entries" => 1, "cursor" => 1}} = Local.status(store, now: @now)
  end

  test "a rebuilding mirror stays hidden until its final page commits", %{store: store} do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    partial = %{"events" => [event(1, %{"host_id" => "host-b"})], "cursor" => 1, "more" => true}
    assert {:ok, context} = Local.apply_page(store, partial, context, now: @now)

    assert {:ok, %{"events" => [], "remote_available" => false, "sync_cursor" => 1}} =
             Local.search(store, "", %{}, now: @now)

    deleted = %{"host_id" => "host-b", "event_id" => id(1), "revision" => 2, "deleted" => true}

    assert {:ok, _} =
             Local.apply_page(
               store,
               page([deleted, event(2, %{"host_id" => "host-b"})], 3),
               context,
               now: @now
             )

    assert {:ok, %{"events" => [remaining], "remote_available" => true}} =
             Local.search(store, "", %{}, now: @now)

    assert remaining["event_id"] == id(2)
  end

  test "a mirror event cannot be deleted as if this host originated it", %{store: store} do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)

    assert {:ok, _} =
             Local.apply_page(store, page([event(1, %{"host_id" => "host-b"})], 1), context,
               now: @now
             )

    assert {:error, :not_origin} = Local.delete(store, id(1), sync: true, now: @now)
    assert {:ok, %{"entries" => 1, "pending" => 0}} = Local.status(store, now: @now)
  end

  test "lowering the byte budget cannot block explicit deletion", %{store: store} do
    assert {:ok, _} = Local.record(store, event(1), now: @now)
    assert {:ok, _} = Local.record(store, event(2), now: @now)
    assert :ok = Local.init(store, host_id: "host-a", account: "alice", max_bytes: 1)
    assert {:ok, %{"deleted" => true}} = Local.delete(store, id(1), now: @now)
    assert {:ok, %{"events" => [remaining]}} = Local.search(store, "", %{}, now: @now)
    assert remaining["event_id"] == id(2)
  end

  test "generation replacement removes the mirror and retires the old queue", %{store: store} do
    assert {:ok, old} = Local.authorize(store, grant(), now: @now)
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)

    assert {:ok, _} =
             Local.apply_page(store, page([event(2, %{"host_id" => "host-b"})], 1), old,
               now: @now
             )

    assert {:ok, current} =
             Local.authorize(store, grant(%{"generation" => 2, "group_id" => "new-group"}),
               now: @now + 1
             )

    assert {:ok, []} = Local.pending(store, current, 50, now: @now + 1)

    assert {:ok, %{"events" => [local], "sync_cursor" => 0}} =
             Local.search(store, "", %{}, now: @now + 1)

    assert local["event_id"] == id(1)
    assert {:error, :stale_generation} = Local.authorize(store, grant(), now: @now + 1)

    assert {:error, :stale_authorization} =
             Local.apply_page(store, page([], 1), old, now: @now + 1)

    assert {:ok, _} = Local.record(store, event(1, %{"revision" => 2}), sync: true, now: @now + 1)
    assert {:ok, []} = Local.pending(store, current, 50, now: @now + 1)
    assert {:ok, _} = Local.record(store, event(3), sync: true, now: @now + 1)
    assert {:ok, [_]} = Local.pending(store, current, 50, now: @now + 1)
  end

  test "only a complete pull extends visibility and shortened grants take effect immediately", %{
    store: store
  } do
    assert {:error, :invalid_grant} =
             Local.authorize(store, grant(%{"lease_seconds" => 901}), now: @now)

    assert {:ok, initial} = Local.authorize(store, grant(), now: @now)
    assert {:ok, _} = Local.apply_page(store, page([], 0), initial, now: @now)
    assert {:ok, _} = Local.authorize(store, grant(), now: @now + 5)
    assert {:ok, %{"mirror_expires_at" => deadline}} = Local.status(store, now: @now + 5)
    assert deadline == @now + 600
    assert {:ok, _} = Local.authorize(store, grant(%{"lease_seconds" => 10}), now: @now + 6)
    assert {:ok, context} = Local.authorize(store, grant(), now: @now + 7)
    assert {:ok, %{"mirror_expires_at" => short}} = Local.status(store, now: @now + 7)
    assert short == @now + 16

    assert {:ok, %{"mirror_ready" => false, "mirror_expires_at" => nil}} =
             Local.status(store, now: @now + 16)

    assert {:ok, %{"mirror_ready" => true}} =
             Local.apply_page(store, page([], 0), context, now: @now + 17)

    assert {:ok, %{"mirror_expires_at" => renewed}} = Local.status(store, now: @now + 17)
    assert renewed == @now + 607
  end

  test "lease expiry and backwards time clear remote content but preserve local history", %{
    store: store
  } do
    assert {:ok, _} = Local.record(store, event(1), now: @now)
    assert {:ok, context} = Local.authorize(store, grant(%{"lease_seconds" => 10}), now: @now)

    assert {:ok, _} =
             Local.apply_page(store, page([event(2, %{"host_id" => "host-b"})], 1), context,
               now: @now
             )

    assert {:ok, %{"events" => [_], "remote_available" => false}} =
             Local.search(store, "", %{}, now: @now + 10)

    assert [] = rows(store, "SELECT * FROM shell_history_events WHERE local = 0")

    assert {:ok, context} = Local.authorize(store, grant(), now: @now + 11)

    assert {:ok, _} =
             Local.apply_page(store, page([event(2, %{"host_id" => "host-b"})], 1), context,
               now: @now + 11
             )

    assert {:ok, %{"remote_available" => false}} = Local.search(store, "", %{}, now: @now)
    assert [] = rows(store, "SELECT * FROM shell_history_events WHERE local = 0")
  end

  test "lease expiry holds the queue and same-generation renewal resumes offline events", %{
    store: store
  } do
    assert {:ok, old} = Local.authorize(store, grant(%{"lease_seconds" => 10}), now: @now)
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)
    assert :ok = Local.expire(store, now: @now + 10)
    assert {:ok, _} = Local.record(store, event(2), sync: true, now: @now + 10)
    assert {:error, :stale_authorization} = Local.pending(store, old, 50, now: @now + 1_800)
    assert {:ok, context} = Local.authorize(store, grant(), now: @now + 1_800)
    assert {:ok, [_, _]} = Local.pending(store, context, 50, now: @now + 1_800)
    assert {:ok, %{"events" => [_, _]}} = Local.search(store, "", %{}, now: @now + 1_800)
  end

  test "explicit sharing disable retires every pending revision and a local delete stays private",
       %{store: store} do
    assert {:ok, _} = Local.authorize(store, grant(), now: @now)
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)
    assert {:ok, _} = Local.record(store, event(2), sync: true, now: @now)
    assert :ok = Local.init(store, host_id: "host-a", account: "alice", sync: false)
    assert {:ok, _} = Local.delete(store, id(1), sync: false, now: @now)
    assert {:ok, context} = Local.authorize(store, grant(), now: @now + 1)
    assert {:ok, []} = Local.pending(store, context, 50, now: @now + 1)
    assert {:ok, _} = Local.record(store, event(2, %{"revision" => 2}), sync: true, now: @now + 1)
    assert {:ok, []} = Local.pending(store, context, 50, now: @now + 1)
  end

  test "an explicitly private retry withdraws an already queued event", %{store: store} do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)
    assert {:ok, _} = Local.record(store, event(1), sync: false, now: @now)
    assert {:ok, []} = Local.pending(store, context, 50, now: @now)
    assert {:ok, _} = Local.record(store, event(1, %{"revision" => 2}), sync: true, now: @now)
    assert {:ok, []} = Local.pending(store, context, 50, now: @now)
  end

  test "an expired in-flight page cannot roll back the durable mirror purge", %{store: store} do
    assert {:ok, context} = Local.authorize(store, grant(%{"lease_seconds" => 10}), now: @now)

    assert {:ok, context} =
             Local.apply_page(store, page([event(1, %{"host_id" => "host-b"})], 1), context,
               now: @now
             )

    assert {:error, :stale_authorization} =
             Local.apply_page(store, page([event(2, %{"host_id" => "host-b"})], 2), context,
               now: @now + 11
             )

    assert [] = rows(store, "SELECT * FROM shell_history_events WHERE local = 0")
  end

  test "retention removes content while retaining identities and never invents execution time", %{
    store: store
  } do
    assert :ok = Local.init(store, host_id: "host-a", account: "alice", retention_days: 1)
    assert {:ok, _} = Local.record(store, event(1, %{"occurred_at" => @now - 86_401}), now: @now)
    assert {:ok, _} = Local.record(store, event(2, %{"occurred_at" => nil}), now: @now)

    assert {:ok, %{"events" => [%{"occurred_at" => nil}]}} =
             Local.search(store, "", %{}, now: @now)

    assert {:ok, %{"pruned" => true}} =
             Local.record(store, event(1, %{"occurred_at" => @now - 86_401}), now: @now)

    assert {:ok, %{"events" => []}} = Local.search(store, "", %{}, now: @now + 86_401)
    assert {:ok, %{"entries" => 2}} = Local.status(store, now: @now + 86_401)
  end

  test "pending events survive retention until their ACK", %{store: store} do
    assert :ok = Local.init(store, host_id: "host-a", account: "alice", retention_days: 1)
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)

    assert {:ok, old} =
             Local.record(store, event(1, %{"occurred_at" => @now - 86_401}),
               sync: true,
               now: @now
             )

    assert {:ok, %{"events" => [_]}} = Local.search(store, "", %{}, now: @now)
    assert {:ok, 1} = Local.acknowledge(store, [ack(old, "accepted")], [old], context, now: @now)
    assert {:ok, %{"events" => []}} = Local.search(store, "", %{}, now: @now)
  end

  test "capacity is bounded without dropping tombstones or advancing a failed page", %{
    store: store
  } do
    assert :ok = Local.init(store, host_id: "host-a", account: "alice", max_entries: 2)
    assert {:ok, _} = Local.record(store, event(1), now: @now)
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    remote = [event(2, %{"host_id" => "host-b"}), event(3, %{"host_id" => "host-b"})]
    assert {:error, :capacity} = Local.apply_page(store, page(remote, 2), context, now: @now)
    assert {:ok, %{"entries" => 1, "cursor" => 0}} = Local.status(store, now: @now)
    assert {:ok, _} = Local.delete(store, id(2), now: @now)
    assert {:error, :capacity} = Local.record(store, event(3), now: @now)
    assert {:ok, _} = Local.delete(store, id(1), now: @now)
    assert {:error, :capacity} = Local.record(store, event(3), now: @now)
  end

  test "byte budget rejects a record and its outbox together", %{store: store} do
    assert :ok = Local.init(store, host_id: "host-a", account: "alice", max_bytes: 100)
    assert {:error, :capacity} = Local.record(store, event(1), sync: true, now: @now)
    assert {:ok, %{"entries" => 0, "pending" => 0}} = Local.status(store, now: @now)
  end

  test "import manifests, duplicate pages, and filtered-empty pages are durable", %{store: store} do
    one = event(1, %{"source" => "import", "occurred_at" => nil}) |> Map.delete("revision")
    first = manifest(1)

    assert {:ok, %{"inserted" => 1}} =
             Local.import_page(store, first, [one], sync: false, now: @now)

    assert {:ok, %{"inserted" => 0, "duplicates" => 1}} =
             Local.import_page(store, first, [one], sync: false, now: @now)

    assert {:ok, %{"inserted" => 0}} = Local.import_page(store, manifest(2), [], now: @now)
    assert {:ok, saved} = Local.manifest(store, "source-hash", "file-generation")
    assert saved == manifest(2)

    assert {:ok, %{"manifest" => ^saved, "inserted" => 0}} =
             Local.import_page(store, first, [one], now: @now)

    assert {:ok, %{"events" => [%{"occurred_at" => nil, "revision" => 1}]}} =
             Local.search(store, "", %{}, now: @now)
  end

  test "a partial import failure cannot commit events or its manifest", %{store: store} do
    events = [
      event(1, %{"source" => "import"}),
      event(2, %{"source" => "import", "command" => nil})
    ]

    assert {:error, :invalid_event} = Local.import_page(store, manifest(2), events, now: @now)
    assert {:error, :not_found} = Local.manifest(store, "source-hash", "file-generation")
    assert {:ok, %{"entries" => 0}} = Local.status(store, now: @now)
  end

  test "import boundary changes and same-position conflicting replays are rejected", %{
    store: store
  } do
    first = event(1, %{"source" => "import"})
    assert {:ok, _} = Local.import_page(store, manifest(1), [first], now: @now)

    assert {:error, :import_conflict} =
             Local.import_page(store, manifest(1), [event(2, %{"source" => "import"})], now: @now)

    changed = Map.put(manifest(2), "boundary_sha256", String.duplicate("b", 64))
    assert {:error, :import_boundary_changed} = Local.import_page(store, changed, [], now: @now)
    assert {:ok, %{"position" => 1}} = Local.manifest(store, "source-hash", "file-generation")
  end

  defp event(n, extra \\ %{}) do
    Map.merge(
      %{
        "event_id" => id(n),
        "revision" => 1,
        "shell" => "bash",
        "session_id" => "session-a",
        "seq" => n,
        "source" => "live",
        "command" => "git status",
        "cwd" => nil,
        "repo" => nil,
        "occurred_at" => @now,
        "duration_ms" => nil,
        "exit_code" => nil
      },
      extra
    )
  end

  defp id(n), do: "00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")

  defp grant(extra \\ %{}),
    do:
      Map.merge(
        %{
          "generation" => 1,
          "group_id" => "group-a",
          "lease_seconds" => 600,
          "push" => true,
          "pull" => true
        },
        extra
      )

  defp page(events, cursor), do: %{"events" => events, "cursor" => cursor, "more" => false}
  defp ack(event, status), do: Map.take(event, ~w(event_id revision)) |> Map.put("status", status)

  defp manifest(position),
    do: %{
      "version" => 1,
      "source_id" => "source-hash",
      "generation" => "file-generation",
      "position" => position,
      "shell" => "bash",
      "record_count" => 3,
      "boundary_bytes" => 100,
      "boundary_sha256" => String.duplicate("a", 64)
    }

  defp rows(store, sql) do
    assert {:ok, result} = Store.query(store, sql)
    result.rows
  end
end
