defmodule Backplane.Memory.ShellHistoryTest do
  use Backplane.Memory.DataCase, async: false
  alias Backplane.Memory.{Record, ShellHistory}
  alias Backplane.Memory.ShellHistory.Search

  defp grant(host, rights \\ [:push, :pull, :agent], group \\ "pair") do
    {:ok, d} =
      ShellHistory.grant(%{
        group_id: group,
        host_id: host,
        account: "dev",
        permissions: rights,
        expires_at: DateTime.add(DateTime.utc_now(), 7200)
      })

    d
  end

  defp call(d, op, attrs \\ %{}) do
    ShellHistory.request(
      d.host_id,
      "shell_history_" <> op,
      Map.merge(
        %{"account" => d.account, "group_id" => d.group_id, "generation" => d.generation},
        attrs
      )
    )
  end

  defp example(n) do
    %{
      "event_id" => Ecto.UUID.generate(),
      "revision" => 2,
      "seq" => n,
      "session_id" => "term",
      "source" => "live",
      "command" => "mix test --only foo%_bar",
      "occurred_at" => 100,
      "exit_code" => 0,
      "shell" => "bash",
      "cwd" => "src",
      "repo" => "demo"
    }
  end

  defp push(d, events), do: call(d, "push", %{"events" => events})

  test "two devices, independent executions, lost ACKs and restart cursor" do
    a = grant("a")
    b = grant("b")
    events = [example(1), Map.merge(example(2), %{"shell" => "fish", "session_id" => "two"})]
    assert {:ok, %{"lease_seconds" => 900, "push" => true}} = call(a, "hello")
    assert {:ok, %{"results" => results}} = push(a, events)
    assert Enum.all?(results, &(&1["status"] == "accepted"))

    for _ <- 1..10 do
      assert {:ok, %{"results" => results}} = push(a, events)
      assert Enum.all?(results, &(&1["status"] == "duplicate"))
    end

    assert {:ok, %{"events" => [one], "cursor" => 1, "more" => true}} =
             call(b, "pull", %{"limit" => 1})

    assert one["host_id"] == "a"

    assert {:ok, %{"events" => [two], "cursor" => 2, "more" => false}} =
             call(b, "pull", %{"cursor" => 1})

    refute one["event_id"] == two["event_id"]
    assert {:ok, %{"events" => []}} = call(b, "pull", %{"cursor" => 2})
    assert {:ok, %{"events" => []}} = call(grant("other", [:pull], "elsewhere"), "pull")
    assert repo().aggregate(Record, :count) == 0
  end

  test "live completion dominates late starts, conflicts cannot replace the command" do
    d = grant("a")
    complete = example(1)
    start = complete |> Map.put("revision", 1) |> Map.delete("exit_code")
    conflict = Map.put(complete, "command", "mix deps.get")
    assert {:ok, %{"results" => r}} = push(d, [start, complete, start, conflict])
    assert Enum.map(r, & &1["status"]) == ~w(accepted accepted stale rejected)
    assert {:ok, %{"events" => [%{"exit_code" => 0, "revision" => 2}]}} = call(d, "pull")
  end

  test "ungranted, wrong-account, forged origins and expired generations are denied" do
    assert {:error, :forbidden} =
             ShellHistory.request("a", "shell_history_hello", %{"account" => "dev"})

    d = grant("a")
    assert {:error, :forbidden} = call(d, "hello", %{"account" => "other"})
    assert {:error, :forbidden} = call(d, "pull", %{"host_id" => "b"})
    assert {:error, :forbidden} = call(d, "push", %{"group_id" => "b"})

    assert {:ok, %{"results" => [%{"status" => "rejected"}]}} =
             push(d, [Map.put(example(1), "host_id", "b")])

    assert :ok = ShellHistory.revoke("a", "dev")
    assert {:error, :forbidden} = call(d, "hello")
    replacement = grant("a", [:pull])
    assert {:error, :forbidden} = call(d, "pull")
    assert {:error, :forbidden} = push(replacement, [example(1)])

    assert {:error, :forbidden} =
             call(replacement, "agent_search", %{"task_id" => Ecto.UUID.generate()})
  end

  test "mixed invalid or sensitive inputs never reach the stream" do
    d = grant("a")

    bad =
      for cmd <- [
            " echo private",
            "env",
            "curl --header 'Authorization: Bearer synthetic'",
            "export DEMO=private",
            "echo " <> String.duplicate("x", 40)
          ] do
        Map.put(example(1), "command", cmd)
      end

    assert {:ok, %{"results" => r}} =
             push(d, [nil, %{}, Map.put(example(1), "cwd", ".ssh") | bad])

    assert Enum.all?(r, &(&1["status"] == "rejected"))
    assert {:ok, %{"events" => []}} = call(d, "pull")
  end

  test "literal punctuation, time bounds, exit status and stable keyset ordering" do
    d = grant("a")

    assert {:ok, _} =
             push(d, [
               example(1),
               example(2),
               Map.merge(example(3), %{
                 "source" => "import",
                 "revision" => 1,
                 "exit_code" => nil,
                 "occurred_at" => nil
               })
             ])

    query = %{
      "query" => "%_",
      "limit" => 1,
      "cwd" => "src",
      "repo" => "demo",
      "shell" => "bash",
      "host_id" => "a"
    }

    assert {:ok, %{"events" => [a], "next_cursor" => c1}} = call(d, "search", query)

    assert {:ok, %{"events" => [b], "next_cursor" => c2}} =
             call(d, "search", Map.put(query, "cursor", c1))

    assert a["event_id"] < b["event_id"]

    assert {:ok, %{"events" => [%{"occurred_at" => nil}], "next_cursor" => nil}} =
             call(d, "search", Map.put(query, "cursor", c2))

    assert {:ok, %{"events" => [_, _]}} =
             call(d, "search", %{"since" => 100, "until" => 100, "exit_code" => 0})

    assert {:ok, %{"events" => []}} = call(d, "search", %{"query" => "ABC%_"})
  end

  test "task search is separately authorized, projected and budgeted" do
    a = grant("a")
    b = grant("b")
    assert {:ok, _} = push(a, [example(1), example(2)])

    assert {:ok, id} =
             Search.authorize("b", "dev", ["a"], 1, DateTime.add(DateTime.utc_now(), 60))

    p = %{"task_id" => id, "query" => "mix"}
    assert {:error, :forbidden} = call(a, "agent_search", p)
    assert {:ok, %{"results" => [result], "untrusted" => true}} = call(b, "agent_search", p)
    assert result["tool"] == "mix"
    refute Map.has_key?(result, "command")
    refute Map.has_key?(result, "cwd")
    assert {:error, :forbidden} = call(b, "agent_search", p)
  end

  test "reviewed deletion is scoped, repeatable and wins over offline replay" do
    d = grant("a")
    e = example(1)
    assert {:ok, _} = push(d, [e])
    assert [] = ShellHistory.preview_delete("a", 0, 100)
    assert [row] = ShellHistory.preview_delete("a", 100, 101)
    refute Map.has_key?(row, :body)
    assert {:ok, 1} = ShellHistory.delete_selected("pair", [row])
    assert {:ok, 0} = ShellHistory.delete_selected("pair", [row])
    assert {:ok, %{"results" => [%{"status" => "deleted"}]}} = push(d, [e])
    assert {:ok, %{"events" => [%{"deleted" => true} = mark]}} = call(d, "pull")
    refute Map.has_key?(mark, "command")
    assert {:ok, %{"events" => []}} = call(d, "search")
  end

  test "origin filters and case-sensitive keysets are independent of the requesting device" do
    d = grant("reader", [:pull])
    for host <- ~w(a Z), do: assert({:ok, _} = push(grant(host), [example(1)]))

    assert {:ok, %{"events" => [%{"host_id" => "Z"}], "next_cursor" => c}} =
             call(d, "search", %{"limit" => 1})

    assert {:ok, %{"events" => [%{"host_id" => "a"}]}} = call(d, "search", %{"cursor" => c})
    assert {:ok, %{"events" => [%{"host_id" => "Z"}]}} = call(d, "search", %{"host_id" => "Z"})
    assert {:ok, %{"events" => []}} = call(d, "search", %{"host_id" => "outside"})
  end

  test "expiry without a connected client leaves a durable deletion and invalidates a task on regrant" do
    a = grant("origin")
    b = grant("reader")
    item = example(1)
    assert {:ok, _} = push(a, [item])

    assert {:ok, id} =
             Search.authorize(
               "reader",
               "dev",
               ["origin"],
               3,
               DateTime.add(DateTime.utc_now(), 60)
             )

    grant("origin")
    assert {:error, :forbidden} = call(b, "agent_search", %{"task_id" => id, "query" => "mix"})
    import Ecto.Query

    repo().update_all(from(e in "shell_history_entries", where: e.host_id == "origin"),
      set: [expires_at: 0]
    )

    assert :ok = ShellHistory.Retention.sweep()
    assert {:ok, %{"events" => [%{"deleted" => true}]}} = call(b, "pull", %{"cursor" => 1})
    assert {:ok, %{"results" => [%{"status" => "deleted"}]}} = push(grant("origin"), [item])
  end

  test "delayed completion cannot revive an expired start between sweep batches" do
    import Ecto.Query
    d = grant("delayed")
    completion = example(1)
    start = completion |> Map.put("revision", 1) |> Map.delete("exit_code")
    assert {:ok, _} = push(d, [start])

    repo().update_all(from(e in "shell_history_entries", where: e.host_id == "delayed"),
      set: [expires_at: 0]
    )

    assert {:ok, %{"results" => [%{"status" => "deleted"}]}} = push(d, [completion])
    assert {:ok, %{"events" => []}} = call(d, "search")
    assert {:ok, %{"events" => [%{"deleted" => true}]}} = call(d, "pull", %{"cursor" => 1})
  end

  test "extending a live grant preserves generation and tasks without reviving a revoked device" do
    d = grant("renew")
    later = DateTime.from_unix!(d.expires_at + 120)

    assert {:ok, id} =
             Search.authorize("renew", "dev", ["renew"], 2, DateTime.add(DateTime.utc_now(), 60))

    assert {:error, :forbidden} = ShellHistory.renew("renew", "other", d.generation, later)
    assert {:error, :invalid_grant} = ShellHistory.renew("renew", "dev", d.generation + 1, later)
    assert {:ok, updated} = ShellHistory.renew("renew", "dev", d.generation, later)
    assert updated.expires_at == DateTime.to_unix(later)
    assert updated.permissions == d.permissions
    assert updated.generation == d.generation
    assert {:ok, ^updated} = ShellHistory.renew("renew", "dev", d.generation, later)
    assert {:ok, _} = call(d, "agent_search", %{"task_id" => id, "query" => "mix"})
    assert :ok = ShellHistory.revoke("renew", "dev")
    assert {:error, :forbidden} = ShellHistory.renew("renew", "dev", d.generation, later)
  end
end
