defmodule Backplane.Memory.LLM.StreamTest do
  use ExUnit.Case, async: false
  alias Backplane.Memory.LLM.Stream

  @delta ~s(data: {"type":"response.output_text.delta","delta":"ok"}\n\n)
  @done ~s(data: {"type":"response.completed","response":{"status":"completed","output":[]}}\n\n)

  test "the first-token and absolute connection budgets are 600s and 3600s" do
    assert Backplane.LLM.MemoryStream.first_token_timeout() == 600_000
    assert Backplane.LLM.MemoryStream.connection_timeout() == 3_600_000
  end

  test "a truncated response reports the provider stop reason" do
    request = fn emit ->
      emit.(
        ~s(data: {"type":"response.incomplete","response":{"status":"incomplete","output":[]}}\n\n)
      )

      {:ok, %{status: 200}}
    end

    assert {:error, :max_output_tokens} = Stream.run(:openai_responses, request)
  end

  test "headers, keepalives and lifecycle events do not satisfy the first token deadline" do
    owner = self()

    request = fn emit ->
      send(owner, {:request, self()})

      for _ <- 1..50 do
        emit.(": ping\n\ndata: {\"type\":\"response.created\"}\n\n")
        Process.sleep(10)
      end

      emit.(@delta <> @done)
      {:ok, %{status: 200}}
    end

    assert {:error, :first_token_timeout} = Stream.run(:openai_responses, request, 100, 1_000)
    assert_received {:request, pid}
    refute Process.alive?(pid)
  end

  test "a split first token disables the first deadline for the rest of this connection" do
    request = fn emit ->
      <<prefix::binary-size(18), rest::binary>> = @delta
      emit.(prefix)
      emit.(rest)
      Process.sleep(750)
      emit.(@done)
      {:ok, %{status: 200}}
    end

    assert {:ok, %{content: "ok", tool_calls: []}} =
             Stream.run(:openai_responses, request, 500, 2_000)
  end

  test "tool calls count as output and the absolute deadline includes the wait for first output" do
    request = fn emit ->
      Process.sleep(70)

      emit.(
        ~s(data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","name":"read_chunk","id":"c1","input":{}}}\n\n)
      )

      Process.sleep(210)

      emit.(
        ~s(data: {"type":"content_block_stop","index":0}\n\ndata: {"type":"message_stop"}\n\n)
      )

      {:ok, %{status: 200}}
    end

    assert {:error, :connection_timeout} = Stream.run(:anthropic, request, 150, 240)

    assert {:ok, %{tool_calls: [%{name: "read_chunk"}]}} =
             Stream.run(:anthropic, request, 150, 1_000)
  end
end
