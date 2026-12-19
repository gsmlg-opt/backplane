defmodule Backplane.HostAgent.ShellHistory.SyncTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Backplane.HostAgent.Memory.Store
  alias Backplane.HostAgent.ShellHistory.{Local, Sync}

  @moduletag :tmp_dir
  @now 1_800_000_000

  setup %{tmp_dir: dir} do
    store = start_supervised!({Store, database: Path.join(dir, "a.db"), pool_size: 1})
    assert :ok = Local.init(store, host_id: "host-a", account: "alice")
    %{store: store}
  end

  test "an offline transport preserves opted-in local events and makes no fallback calls", %{
    store: store
  } do
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)
    {call, script} = script([{"shell_history_hello", {:error, :offline}}])
    assert {:error, :offline} = Sync.run(store, call, now: @now)
    assert {:ok, %{"pending" => 1}} = Local.status(store, now: @now)
    assert {:ok, %{"events" => [_]}} = Local.search(store, "git", %{}, now: @now)
    assert [{"shell_history_hello", %{"account" => "alice"}}] = requests(script)
    assert_finished(script)
  end

  test "an unsupported gateway leaves local history usable and clears prior sharing", %{
    store: store
  } do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)
    assert {:ok, _} = Local.apply_page(store, page([remote(2)], 1), context, now: @now)
    {call, script} = script([{"shell_history_hello", {:error, :unsupported}}])
    assert {:error, :unsupported} = Sync.run(store, call, now: @now)

    assert {:ok, %{"events" => [own], "remote_available" => false}} =
             Local.search(store, "", %{}, now: @now)

    assert own["event_id"] == id(1)
    assert {:ok, %{"pending" => 0}} = Local.status(store, now: @now)
    assert Enum.map(requests(script), &elem(&1, 0)) == ["shell_history_hello"]
  end

  test "three shells synchronize between two isolated stores without an upload feedback loop", %{
    store: first,
    tmp_dir: dir
  } do
    second =
      start_supervised!({Store, id: :store_b, database: Path.join(dir, "b.db"), pool_size: 1})

    assert :ok = Local.init(second, host_id: "host-b", account: "alice")
    hub = start_supervised!({Agent, fn -> hub_state() end})

    for {shell, n} <- Enum.with_index(~w(bash zsh fish), 1) do
      assert {:ok, _} =
               Local.record(
                 first,
                 event(n, %{"shell" => shell, "session_id" => shell <> "-session"}),
                 sync: true,
                 now: @now
               )
    end

    assert {:ok, %{"pushed" => 3}} = Sync.run(first, hub_call(hub, "host-a"), now: @now)

    assert {:ok, %{"pushed" => 0, "pulled" => 3}} =
             Sync.run(second, hub_call(hub, "host-b"), now: @now)

    assert {:ok, %{"events" => events}} = Local.search(second, "git status", %{}, now: @now)
    assert length(events) == 3
    assert Enum.map(events, & &1["shell"]) == ~w(bash zsh fish)
    assert Enum.all?(events, &(&1["host_id"] == "host-a"))
    assert {:ok, %{"pending" => 0}} = Local.status(second, now: @now)

    refute Enum.any?(
             Agent.get(hub, & &1.requests),
             &match?({"host-b", "shell_history_push", _}, &1)
           )

    assert {:error, :offline} = Sync.run(second, fn _, _ -> {:error, :offline} end, now: @now + 1)
    assert {:ok, %{"events" => [_, _, _]}} = Local.search(second, "git", %{}, now: @now + 1)
  end

  test "pulls deletion before pushing a stale local outbox", %{store: store} do
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)
    deleted = %{"host_id" => "host-a", "event_id" => id(1), "revision" => 2, "deleted" => true}

    {call, script} =
      script([
        {"shell_history_hello", {:ok, grant()}},
        {"shell_history_pull", {:ok, page([deleted], 1)}}
      ])

    assert {:ok, %{"pushed" => 0, "pending" => 0}} = Sync.run(store, call, now: @now)
    assert {:ok, %{"events" => []}} = Local.search(store, "", %{}, now: @now)

    assert Enum.map(requests(script), &elem(&1, 0)) == [
             "shell_history_hello",
             "shell_history_pull"
           ]

    assert_finished(script)
  end

  test "a lost push ACK retries the same identity without another server event", %{store: store} do
    hub = start_supervised!({Agent, fn -> %{hub_state() | drop_ack: true} end})
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)
    call = hub_call(hub, "host-a")
    assert {:error, :offline} = Sync.run(store, call, now: @now)
    assert {:ok, %{"pending" => 1}} = Local.status(store, now: @now)
    assert {:ok, %{"pending" => 0}} = Sync.run(store, call, now: @now + 1)
    assert Agent.get(hub, &length(&1.changes)) == 1

    pushes =
      Agent.get(hub, & &1.requests) |> Enum.filter(&match?({_, "shell_history_push", _}, &1))

    assert length(pushes) == 2

    assert Enum.map(pushes, fn {_, _, p} ->
             Enum.map(p["events"], &Map.take(&1, ~w(event_id revision)))
           end) == [
             [%{"event_id" => id(1), "revision" => 1}],
             [%{"event_id" => id(1), "revision" => 1}]
           ]
  end

  test "partial ACKs settle only their named revisions", %{store: store} do
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)
    assert {:ok, _} = Local.record(store, event(2), sync: true, now: @now)

    {call, script} =
      script([
        {"shell_history_hello", {:ok, grant()}},
        {"shell_history_pull", {:ok, page([], 0)}},
        {"shell_history_push",
         fn payload -> {:ok, %{"results" => [ack(hd(payload["events"]), "accepted")]}} end},
        {"shell_history_push",
         fn payload ->
           {:ok, %{"results" => Enum.map(payload["events"], &ack(&1, "accepted"))}}
         end},
        {"shell_history_pull",
         {:ok, page([event(1, %{"host_id" => "host-a"}), event(2, %{"host_id" => "host-a"})], 2)}}
      ])

    assert {:ok, %{"pushed" => 2, "pending" => 0}} = Sync.run(store, call, now: @now)
    pushes = Enum.filter(requests(script), &match?({"shell_history_push", _}, &1))
    assert Enum.map(pushes, fn {_, payload} -> length(payload["events"]) end) == [2, 1]
    assert_finished(script)
  end

  test "an unexpected ACK cannot acknowledge an unsent event", %{store: store} do
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)

    {call, script} =
      script([
        {"shell_history_hello", {:ok, grant()}},
        {"shell_history_pull", {:ok, page([], 0)}},
        {"shell_history_push", {:ok, %{"results" => [ack(event(9), "accepted")]}}}
      ])

    assert {:error, :invalid_ack} = Sync.run(store, call, now: @now)
    assert {:ok, %{"pending" => 1}} = Local.status(store, now: @now)
    assert_finished(script)
  end

  test "successful hello cannot extend visibility past a failed pull, even on repeated retries",
       %{store: store} do
    assert :ok = Local.init(store, host_id: "host-a", account: "alice", max_entries: 1)
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    assert {:ok, _} = Local.apply_page(store, page([remote(1)], 1), context, now: @now)
    deletion = remote(1, %{"revision" => 2, "deleted" => true})

    retry = fn
      "shell_history_hello", _ -> {:ok, grant()}
      "shell_history_pull", %{"cursor" => 1} -> {:ok, page([remote(2), deletion], 3)}
    end

    for elapsed <- [500, 1_000, 1_500] do
      opts = [now: @now + elapsed]
      assert {:error, :capacity} = Sync.run(store, retry, opts)
      assert {:ok, %{"sync_cursor" => 1} = page} = Local.search(store, "", %{}, opts)
      assert page["remote_available"] == elapsed < 600
      assert length(page["events"]) == if(elapsed < 600, do: 1, else: 0)
    end

    assert :ok = Local.init(store, host_id: "host-a", account: "alice", max_entries: 2)
    assert {:ok, %{"cursor" => 3}} = Sync.run(store, retry, now: @now + 1_501)

    assert {:ok, %{"events" => [remaining], "remote_available" => true}} =
             Local.search(store, "", %{}, now: @now + 1_501)

    assert remaining["event_id"] == id(2)
  end

  test "a transient pull error retains only the previous lease and partial catch-up hides the mirror",
       %{store: store} do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    assert {:ok, _} = Local.apply_page(store, page([remote(1)], 1), context, now: @now)
    assert {:ok, _} = Local.record(store, event(3), sync: false, now: @now)

    {call, script} =
      script([
        {"shell_history_hello", {:ok, grant()}},
        {"shell_history_pull", {:error, :offline}},
        {"shell_history_hello", {:ok, grant()}},
        {"shell_history_pull", {:ok, page([remote(2)], 2, true)}},
        {"shell_history_hello", {:ok, grant()}},
        {"shell_history_pull", {:ok, page([remote(1, %{"revision" => 2, "deleted" => true})], 3)}}
      ])

    assert {:error, :offline} = Sync.run(store, call, now: @now + 10)

    assert {:ok, %{"remote_available" => true, "events" => [_, _]}} =
             Local.search(store, "", %{}, now: @now + 11)

    assert {:ok, %{"cursor" => 2, "more" => true}} =
             Sync.run(store, call, now: @now + 20, max_pages: 1)

    assert {:ok, %{"remote_available" => false, "last_synced_at" => @now, "events" => [own]}} =
             Local.search(store, "", %{}, now: @now + 21)

    assert own["host_id"] == "host-a"
    assert {:ok, %{"cursor" => 3}} = Sync.run(store, call, now: @now + 30)

    assert {:ok, %{"remote_available" => true, "events" => [_, _] = events}} =
             Local.search(store, "", %{}, now: @now + 31)

    refute Enum.any?(events, &(&1["event_id"] == id(1)))
    assert_finished(script)
  end

  test "pages commit independently and a failed page resumes from the durable cursor", %{
    store: store
  } do
    {call, script} =
      script([
        {"shell_history_hello", {:ok, grant()}},
        {"shell_history_pull", {:ok, page([remote(1)], 1, true)}},
        {"shell_history_pull", {:ok, page([remote(2), remote(3, %{"revision" => 0})], 3)}},
        {"shell_history_hello", {:ok, grant()}},
        {"shell_history_pull", {:ok, page([remote(2)], 2)}}
      ])

    assert {:error, :invalid_event} = Sync.run(store, call, now: @now)
    assert {:ok, %{"cursor" => 1, "entries" => 1}} = Local.status(store, now: @now)
    assert {:ok, %{"cursor" => 2}} = Sync.run(store, call, now: @now)
    cursors = for {"shell_history_pull", payload} <- requests(script), do: payload["cursor"]
    assert cursors == [0, 1, 1]
    assert_finished(script)
  end

  test "a bounded incomplete catch-up never uploads before its deletion backlog", %{store: store} do
    assert {:ok, _} = Local.record(store, event(9), sync: true, now: @now)

    {call, script} =
      script([
        {"shell_history_hello", {:ok, grant()}},
        {"shell_history_pull", {:ok, page([remote(1)], 1, true)}}
      ])

    assert {:ok, %{"cursor" => 1, "more" => true, "pushed" => 0, "pending" => 1}} =
             Sync.run(store, call, now: @now, max_pages: 1)

    assert Enum.map(requests(script), &elem(&1, 0)) == [
             "shell_history_hello",
             "shell_history_pull"
           ]
  end

  test "an in-flight response cannot cross an authorization generation", %{store: store} do
    assert {:ok, context} = Local.authorize(store, grant(), now: @now)
    assert {:ok, _} = Local.apply_page(store, page([remote(1)], 1), context, now: @now)

    {call, script} =
      script([
        {"shell_history_hello", {:ok, grant()}},
        {"shell_history_pull",
         fn _ ->
           {:ok, _} =
             Local.authorize(store, grant(%{"generation" => 2, "group_id" => "other-group"}),
               now: @now
             )

           {:ok, page([remote(2)], 2)}
         end}
      ])

    assert {:error, :stale_authorization} = Sync.run(store, call, now: @now)

    assert {:ok, %{"generation" => 2, "entries" => 0, "cursor" => 0}} =
             Local.status(store, now: @now)

    assert_finished(script)
  end

  test "lease expiry during transport denies the page and purges the old mirror", %{store: store} do
    clock = start_supervised!({Agent, fn -> @now end}, id: :clock)
    now = fn -> Agent.get(clock, & &1) end
    assert {:ok, context} = Local.authorize(store, grant(), now: now)
    assert {:ok, _} = Local.apply_page(store, page([remote(1)], 1), context, now: now)

    {call, script} =
      script([
        {"shell_history_hello", {:ok, grant(%{"lease_seconds" => 10})}},
        {"shell_history_pull",
         fn _ ->
           Agent.update(clock, fn _ -> @now + 11 end)
           {:ok, page([remote(2)], 2)}
         end}
      ])

    assert {:error, :stale_authorization} = Sync.run(store, call, now: now)

    assert {:ok, result} =
             Store.query(store, "SELECT * FROM shell_history_events WHERE local = 0")

    assert result.rows == []
    assert_finished(script)
  end

  test "same-generation renewal after thirty minutes handles tombstones before offline uploads",
       %{store: store} do
    assert {:ok, _} = Local.authorize(store, grant(%{"lease_seconds" => 10}), now: @now)
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)
    assert :ok = Local.expire(store, now: @now + 1_800)
    assert {:ok, _} = Local.record(store, event(2), sync: true, now: @now + 1_800)
    deleted = %{"host_id" => "host-a", "event_id" => id(1), "revision" => 2, "deleted" => true}

    {call, script} =
      script([
        {"shell_history_hello", {:ok, grant()}},
        {"shell_history_pull", {:ok, page([deleted], 1)}},
        {"shell_history_push",
         fn payload ->
           {:ok, %{"results" => Enum.map(payload["events"], &ack(&1, "accepted"))}}
         end},
        {"shell_history_pull", {:ok, page([event(2, %{"host_id" => "host-a"})], 2)}}
      ])

    assert {:ok, %{"pushed" => 1, "pending" => 0}} = Sync.run(store, call, now: @now + 1_800)

    assert [{"shell_history_push", %{"events" => [sent]}}] =
             Enum.filter(requests(script), &match?({"shell_history_push", _}, &1))

    assert sent["event_id"] == id(2)
    assert {:ok, %{"events" => [remaining]}} = Local.search(store, "", %{}, now: @now + 1_800)
    assert remaining["event_id"] == id(2)
    assert_finished(script)
  end

  test "explicit denial during push retires pending sharing", %{store: store} do
    assert {:ok, _} = Local.record(store, event(1), sync: true, now: @now)

    {call, script} =
      script([
        {"shell_history_hello", {:ok, grant()}},
        {"shell_history_pull", {:ok, page([remote(2)], 1)}},
        {"shell_history_push", {:error, :forbidden}}
      ])

    assert {:error, :forbidden} = Sync.run(store, call, now: @now)

    assert {:ok, %{"pending" => 0, "entries" => 1, "pull" => false}} =
             Local.status(store, now: @now)

    assert {:ok, %{"events" => [_]}} = Local.search(store, "", %{}, now: @now)
    assert_finished(script)
  end

  test "transport exceptions return a safe error without logging content", %{store: store} do
    log =
      capture_log(fn ->
        assert {:error, :transport_error} =
                 Sync.run(store, fn _, _ -> raise "synthetic-private-marker" end, now: @now)
      end)

    refute log =~ "synthetic-private-marker"
  end

  defp script(steps) do
    agent = start_supervised!({Agent, fn -> %{steps: steps, requests: []} end}, id: make_ref())

    call = fn message, payload ->
      step =
        Agent.get_and_update(agent, fn state ->
          case state.steps do
            [step | remaining] ->
              {step,
               %{state | steps: remaining, requests: state.requests ++ [{message, payload}]}}

            [] ->
              {nil, %{state | requests: state.requests ++ [{message, payload}]}}
          end
        end)

      case step do
        {^message, response} when is_function(response, 1) -> response.(payload)
        {^message, response} -> response
        _ -> {:error, :unexpected_message}
      end
    end

    {call, agent}
  end

  defp requests(agent), do: Agent.get(agent, & &1.requests)
  defp assert_finished(agent), do: assert(Agent.get(agent, & &1.steps) == [])
  defp hub_state, do: %{events: %{}, changes: [], requests: [], drop_ack: false}

  defp hub_call(agent, host) do
    fn message, payload ->
      Agent.get_and_update(agent, fn state ->
        state = %{state | requests: state.requests ++ [{host, message, payload}]}

        case message do
          "shell_history_hello" ->
            {{:ok, grant()}, state}

          "shell_history_pull" ->
            changes = Enum.drop(state.changes, payload["cursor"]) |> Enum.take(payload["limit"])
            cursor = payload["cursor"] + length(changes)
            {{:ok, page(changes, cursor, cursor < length(state.changes))}, state}

          "shell_history_push" ->
            {results, state} =
              Enum.map_reduce(payload["events"], state, fn event, current ->
                event = Map.put(event, "host_id", host)
                key = {host, event["event_id"]}

                if Map.has_key?(current.events, key) do
                  {ack(event, "duplicate"), current}
                else
                  {ack(event, "accepted"),
                   %{
                     current
                     | events: Map.put(current.events, key, event),
                       changes: current.changes ++ [event]
                   }}
                end
              end)

            if state.drop_ack,
              do: {{:error, :offline}, %{state | drop_ack: false}},
              else: {{:ok, %{"results" => results}}, state}
        end
      end)
    end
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

  defp remote(n, extra \\ %{}), do: event(n, Map.put(extra, "host_id", "host-b"))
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

  defp page(events, cursor, more \\ false),
    do: %{"events" => events, "cursor" => cursor, "more" => more}

  defp ack(event, status), do: Map.take(event, ~w(event_id revision)) |> Map.put("status", status)
end
