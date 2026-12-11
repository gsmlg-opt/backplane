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

    assert {:ok, %{"drained" => 2}} =
             TraceSyncer.drain_once(dir: tmp_dir, channel: self(), channel_module: FakeChannel)

    refute File.exists?(Path.join(tmp_dir, "cursor.json"))

    Process.put({FakeChannel, :reply}, {:error, :disconnected})

    assert {:error, :disconnected} =
             TraceSyncer.drain_once(dir: tmp_dir, channel: self(), channel_module: FakeChannel)

    refute File.exists?(Path.join(tmp_dir, "cursor.json"))
  end

  test "skips cleanly when disconnected", %{tmp_dir: tmp_dir} do
    write_trace_file(tmp_dir, [trace_item(1, "one")])

    assert {:ok, %{"drained" => 0, "status" => "disconnected"}} =
             TraceSyncer.drain_once(dir: tmp_dir, channel_provider: __MODULE__.NoChannel)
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
end
