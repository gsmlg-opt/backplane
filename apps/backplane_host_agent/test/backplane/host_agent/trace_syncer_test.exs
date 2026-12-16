defmodule Backplane.HostAgent.TraceSyncerTest do
  use ExUnit.Case, async: false

  alias Backplane.HostAgent.TraceSyncer

  @moduletag :tmp_dir

  defmodule FakeChannel do
    def push(channel, event, payload, _timeout \\ 5_000) do
      send(channel, {:trace_push, event, payload})

      case Process.get({__MODULE__, :reply}) do
        nil ->
          {:ok,
           %{
             "ok" => true,
             "result" => %{
               "items" => Enum.map(payload["items"], &%{"seq" => &1["seq"], "status" => "ok"})
             }
           }}

        reply ->
          reply
      end
    end
  end

  test "drains trace items with contract payload and advances cursor on ok acks", %{
    tmp_dir: tmp_dir
  } do
    write_trace_file(tmp_dir, [
      trace_item(1, "backplane.host_agent.mcp.request.stop"),
      trace_item(2, "backplane.host_agent.memory.call.stop")
    ])

    assert {:ok, %{"drained" => 2}} =
             TraceSyncer.drain_once(dir: tmp_dir, channel: self(), channel_module: FakeChannel)

    assert_receive {:trace_push, "trace_sync",
                    %{
                      "protocol" => "host_trace.v1",
                      "items" => [%{"seq" => 1}, %{"seq" => 2}]
                    }}

    assert %{"seq" => 2} = read_cursor(tmp_dir)
  end

  test "holds cursor on error ack and push failure", %{tmp_dir: tmp_dir} do
    write_trace_file(tmp_dir, [trace_item(1, "one"), trace_item(2, "two")])

    Process.put(
      {FakeChannel, :reply},
      {:ok,
       %{
         "ok" => true,
         "result" => %{
           "items" => [
             %{"seq" => 1, "status" => "error", "error" => "bad"},
             %{"seq" => 2, "status" => "ok"}
           ]
         }
       }}
    )

    assert {:ok, %{"drained" => 0}} =
             TraceSyncer.drain_once(dir: tmp_dir, channel: self(), channel_module: FakeChannel)

    refute File.exists?(Path.join(tmp_dir, "cursor.json"))

    Process.put({FakeChannel, :reply}, {:error, :disconnected})

    assert {:error, :disconnected} =
             TraceSyncer.drain_once(dir: tmp_dir, channel: self(), channel_module: FakeChannel)

    refute File.exists?(Path.join(tmp_dir, "cursor.json"))
  end

  test "advances across missing retained sequences and stops replaying acknowledged records", %{
    tmp_dir: dir
  } do
    write_cursor(dir, 103)
    write_trace_file(dir, Enum.map(934..1005, &trace_item(&1, "one")))
    opts = [dir: dir, channel: self(), channel_module: FakeChannel, batch_size: 50]

    assert {:ok, %{"drained" => 50}} = TraceSyncer.drain_once(opts)
    assert %{"seq" => 983} = read_cursor(dir)
    assert_receive {:trace_push, "trace_sync", %{"items" => first}}
    assert Enum.map(first, & &1["seq"]) == Enum.to_list(934..983)

    assert {:ok, %{"drained" => 22}} = TraceSyncer.drain_once(opts)
    assert %{"seq" => 1005} = read_cursor(dir)
    assert_receive {:trace_push, "trace_sync", %{"items" => last}}
    assert Enum.map(last, & &1["seq"]) == Enum.to_list(984..1005)

    assert {:ok, %{"drained" => 0}} = TraceSyncer.drain_once(opts)
    refute_receive {:trace_push, _, _}
  end

  test "a failed or missing acknowledgement blocks the retained prefix across gaps", %{
    tmp_dir: dir
  } do
    write_trace_file(dir, Enum.map([10, 20, 30], &trace_item(&1, "one")))
    opts = [dir: dir, channel: self(), channel_module: FakeChannel]

    for blocked <- [[], [%{"seq" => 20, "status" => "error", "error" => "retry"}]] do
      write_cursor(dir, 3)

      Process.put(
        {FakeChannel, :reply},
        {:ok,
         %{
           "items" =>
             [%{"seq" => 10, "status" => "ok"}] ++
               blocked ++ [%{"seq" => 30, "status" => "ok"}]
         }}
      )

      assert {:ok, %{"drained" => 1}} = TraceSyncer.drain_once(opts)
      assert %{"seq" => 10} = read_cursor(dir)
      assert_receive {:trace_push, "trace_sync", %{"items" => [_, _, _]}}

      Process.delete({FakeChannel, :reply})
      assert {:ok, %{"drained" => 2}} = TraceSyncer.drain_once(opts)
      assert %{"seq" => 30} = read_cursor(dir)
      assert_receive {:trace_push, "trace_sync", %{"items" => [%{"seq" => 20}, %{"seq" => 30}]}}
    end
  end

  test "selects the earliest unsent sequence across files and ignores unsolicited acknowledgements",
       %{
         tmp_dir: dir
       } do
    write_cursor(dir, 3)
    write_trace_file(dir, [trace_item(20, "two"), trace_item(30, "three")])

    File.write!(
      Path.join(dir, "traces-2026-07-07.jsonl"),
      Formata.JSON.encode!(trace_item(10, "one")) <> "\n"
    )

    Process.put(
      {FakeChannel, :reply},
      {:ok, %{"items" => Enum.map([10, 20, 30, 999], &%{"seq" => &1, "status" => "ok"})}}
    )

    opts = [dir: dir, channel: self(), channel_module: FakeChannel, batch_size: 2]
    assert {:ok, %{"drained" => 2}} = TraceSyncer.drain_once(opts)
    assert %{"seq" => 20} = read_cursor(dir)
    assert_receive {:trace_push, "trace_sync", %{"items" => [%{"seq" => 10}, %{"seq" => 20}]}}

    assert {:ok, %{"drained" => 1}} = TraceSyncer.drain_once(opts)
    assert %{"seq" => 30} = read_cursor(dir)
    assert_receive {:trace_push, "trace_sync", %{"items" => [%{"seq" => 30}]}}
  end

  test "malformed and conflicting acknowledgements cannot advance past an unconfirmed item", %{
    tmp_dir: dir
  } do
    write_cursor(dir, 3)
    write_trace_file(dir, [trace_item(10, "one"), trace_item(20, "two")])
    opts = [dir: dir, channel: self(), channel_module: FakeChannel]

    Process.put({FakeChannel, :reply}, {:ok, %{"items" => nil}})
    assert {:error, :invalid_ack} = TraceSyncer.drain_once(opts)
    assert %{"seq" => 3} = read_cursor(dir)

    Process.put(
      {FakeChannel, :reply},
      {:ok,
       %{
         "items" => [
           %{"seq" => 10, "status" => "ok"},
           %{"seq" => 10, "status" => "error", "error" => "retry"},
           %{"seq" => 20, "status" => "ok"}
         ]
       }}
    )

    assert {:ok, %{"drained" => 0}} = TraceSyncer.drain_once(opts)
    assert %{"seq" => 3} = read_cursor(dir)
  end

  test "malformed or unordered retained records block advancement instead of becoming gaps", %{
    tmp_dir: dir
  } do
    write_cursor(dir, 3)
    opts = [dir: dir, channel: self(), channel_module: FakeChannel]
    path = Path.join(dir, "traces-2026-07-06.jsonl")

    for body <- [
          "invalid JSON\n" <> Formata.JSON.encode!(trace_item(20, "two")) <> "\n",
          Enum.map_join([20, 10], "", &(Formata.JSON.encode!(trace_item(&1, "one")) <> "\n"))
        ] do
      File.write!(path, body)
      assert {:error, {:trace_read_failed, :invalid_record}} = TraceSyncer.drain_once(opts)
      assert %{"seq" => 3} = read_cursor(dir)
      refute_receive {:trace_push, _, _}
    end
  end

  test "skips cleanly when disconnected", %{tmp_dir: tmp_dir} do
    write_trace_file(tmp_dir, [trace_item(1, "one")])

    assert {:ok, %{"drained" => 0, "status" => "disconnected"}} =
             TraceSyncer.drain_once(dir: tmp_dir, channel_provider: __MODULE__.NoChannel)
  end

  test "publishes a complete cursor and reports write failures without crashing", %{tmp_dir: dir} do
    write_cursor(dir, 3)
    write_trace_file(dir, [trace_item(10, "one")])
    cursor = Path.join(dir, "cursor.json")
    previous = Path.join(dir, "previous")
    File.ln!(cursor, previous)
    opts = [dir: dir, channel: self(), channel_module: FakeChannel]

    assert {:ok, %{"drained" => 1}} = TraceSyncer.drain_once(opts)
    assert read_cursor(dir) == %{"seq" => 10}
    assert Formata.JSON.decode!(File.read!(previous)) == %{"seq" => 3}

    File.rename!(cursor, Path.join(dir, "saved"))
    File.mkdir!(cursor)
    assert {:error, {:cursor_write_failed, _}} = TraceSyncer.drain_once(opts)
    assert File.dir?(cursor)
    assert Path.wildcard(cursor <> ".*") == []
  end

  test "ETF wire selection retains JSONL bytes and advances only the sent prefix", %{tmp_dir: dir} do
    first = Map.put(trace_item(1, "one"), "values", List.duplicate("abcd", 36_500))
    second = Map.put(trace_item(2, "two"), "values", List.duplicate("abcd", 36_500))
    write_trace_file(dir, [first, second])
    path = Path.join(dir, "traces-2026-07-06.jsonl")
    original = File.read!(path)

    assert {:ok, %{"drained" => 1}} =
             TraceSyncer.drain_once(
               dir: dir,
               channel: self(),
               channel_module: FakeChannel,
               wire_context: {"etf_v1", "host:a"}
             )

    assert_receive {:trace_push, "trace_sync", %{"items" => [^first]}}
    assert %{"seq" => 1} = read_cursor(dir)
    assert File.read!(path) == original
  end

  test "blocked item retains its cursor and resumes after explicit JSON rollback", %{tmp_dir: dir} do
    item = Map.put(trace_item(1, "one"), "values", List.duplicate("abcd", 73_000))
    write_trace_file(dir, [item])

    assert {:error, {:wire_blocked, 1, :message_too_large}} =
             TraceSyncer.drain_once(
               dir: dir,
               channel: self(),
               channel_module: FakeChannel,
               wire_context: {"etf_v1", "host:a"}
             )

    refute_receive {:trace_push, _, _}
    refute File.exists?(Path.join(dir, "cursor.json"))

    assert {:ok, %{"drained" => 1}} =
             TraceSyncer.drain_once(
               dir: dir,
               channel: self(),
               channel_module: FakeChannel,
               wire_context: {"json_v2", "host:a"}
             )

    assert %{"seq" => 1} = read_cursor(dir)
  end

  defmodule NoChannel do
    def channel, do: nil
  end

  defp write_trace_file(dir, items) do
    body = Enum.map_join(items, "", &(Formata.JSON.encode!(&1) <> "\n"))
    File.write!(Path.join(dir, "traces-2026-07-06.jsonl"), body)
  end

  defp trace_item(seq, event) do
    %{
      "seq" => seq,
      "trace_id" => String.duplicate("a", 32),
      "span_id" => String.duplicate("b", 16),
      "parent_id" => nil,
      "event" => event,
      "measurements" => %{},
      "metadata" => %{},
      "occurred_at" => "2026-07-06T00:00:00Z"
    }
  end

  defp read_cursor(dir) do
    dir
    |> Path.join("cursor.json")
    |> File.read!()
    |> Formata.JSON.decode!()
  end

  defp write_cursor(dir, seq) do
    File.write!(Path.join(dir, "cursor.json"), Formata.JSON.encode!(%{"seq" => seq}))
  end
end
