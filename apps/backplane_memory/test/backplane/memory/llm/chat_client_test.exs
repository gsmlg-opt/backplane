defmodule Backplane.Memory.LLM.ChatClientTest do
  use ExUnit.Case, async: false

  alias Backplane.Memory.LLM.ChatClient

  @model "test-chat-model"
  @settings_table :backplane_settings
  @tools [
    %{
      name: "write_memory",
      description: "Store a memory",
      parameters: %{"type" => "object", "properties" => %{}}
    }
  ]

  setup do
    HTTP.Test.verify_on_exit!()
    :ok
  end

  defp stub(fun) do
    HTTP.Test.stub(__MODULE__, fun)
    [http_options: [adapter: {HTTP.Test, __MODULE__}]]
  end

  defp respond(status, body) when is_binary(body), do: HTTP.Test.response(status, body)
  defp respond(status, body), do: HTTP.Test.json(body, status)

  defp sse(events), do: Enum.map_join(events, &("data: " <> Formata.JSON.encode!(&1) <> "\n\n"))

  @messages [
    %{role: :system, content: [%{type: :text, text: "remember"}]},
    %{role: :user, content: [%{type: :text, text: "go"}]},
    %{
      role: :assistant,
      content: [
        %{
          type: :tool_call,
          tool_call: %{id: "c1", name: "read_chunk", raw_arguments: {:structured, %{}}}
        }
      ]
    },
    %{role: :tool, tool_call_id: "c1", content: [%{type: :text, text: "result"}]}
  ]

  test "Responses streams function calls and replays tool history without a gateway token" do
    parent = self()

    call = %{
      type: "function_call",
      id: "fc_2",
      call_id: "c2",
      name: "write_memory",
      arguments: ~s({"kind":"fact"})
    }

    adapter = fn request ->
      send(parent, {:request, request})

      respond(
        200,
        sse([
          %{type: "response.output_item.added", output_index: 0, item: %{call | arguments: ""}},
          %{
            type: "response.function_call_arguments.delta",
            item_id: "fc_2",
            delta: call.arguments
          },
          %{type: "response.output_item.done", output_index: 0, item: call},
          %{
            type: "response.completed",
            response: %{
              status: "completed",
              output: [call],
              usage: %{input_tokens: 10, output_tokens: 4}
            }
          }
        ])
      )
    end

    assert {:ok,
            %{
              content: nil,
              tool_calls: [%{id: "c2", name: "write_memory", arguments: %{"kind" => "fact"}}],
              usage: %{input_tokens: 10, output_tokens: 4}
            }} =
             ChatClient.complete(@messages, @tools, [model: @model] ++ stub(adapter))

    assert_received {:request, request}
    assert request.url.path == "/v1/responses"
    assert HTTP.Headers.get_all(request.headers, "x-backplane-memory-capture") == ["skip"]
    assert HTTP.Headers.get_all(request.headers, "x-backplane-memory-origin") == ["agent"]
    assert HTTP.Headers.get_all(request.headers, "authorization") == []
    body = Formata.JSON.decode!(IO.iodata_to_binary(request.body))
    assert body["stream"] and body["store"] == false
    assert body["instructions"] == "remember"

    assert [
             %{"role" => "user"},
             %{"type" => "function_call", "call_id" => "c1"},
             %{"type" => "function_call_output", "call_id" => "c1", "output" => "result"}
           ] = body["input"]

    assert [%{"name" => "write_memory", "type" => "function", "parameters" => %{}}] =
             body["tools"]

    refute Map.has_key?(body, "messages")
  end

  test "Messages uses native system, tool_use and tool_result blocks and split usage" do
    saved = :ets.lookup(@settings_table, "memory.llm_api")

    on_exit(fn ->
      :ets.delete(@settings_table, "memory.llm_api")
      :ets.insert(@settings_table, saved)
    end)

    :ets.insert(@settings_table, {"memory.llm_api", "messages"})
    parent = self()

    adapter = fn request ->
      send(parent, {:request, request})

      respond(
        200,
        sse([
          %{type: "message_start", message: %{usage: %{input_tokens: 11}}},
          %{
            type: "content_block_start",
            index: 0,
            content_block: %{type: "tool_use", id: "c2", name: "write_memory", input: %{}}
          },
          %{
            type: "content_block_delta",
            index: 0,
            delta: %{type: "input_json_delta", partial_json: ~s({"kind":"fact"})}
          },
          %{type: "content_block_stop", index: 0},
          %{type: "message_delta", delta: %{stop_reason: "tool_use"}, usage: %{output_tokens: 9}},
          %{type: "message_stop"}
        ])
      )
    end

    assert {:ok,
            %{
              tool_calls: [%{id: "c2", name: "write_memory", arguments: %{"kind" => "fact"}}],
              usage: %{input_tokens: 11, output_tokens: 9}
            }} =
             ChatClient.complete(@messages, @tools, [model: @model] ++ stub(adapter))

    assert_received {:request, request}
    assert request.url.path == "/v1/messages"
    body = Formata.JSON.decode!(IO.iodata_to_binary(request.body))
    assert body["stream"] and body["max_tokens"] > 0
    assert [%{"text" => "remember"}] = body["system"]

    assert [
             %{"role" => "user"},
             %{"role" => "assistant", "content" => [%{"type" => "tool_use", "id" => "c1"}]},
             %{"role" => "user", "content" => [%{"type" => "tool_result", "tool_use_id" => "c1"}]}
           ] = body["messages"]

    assert [%{"input_schema" => %{}, "name" => "write_memory"}] = body["tools"]
    refute Map.has_key?(body, "input")
  end

  test "rejects incomplete SSE and malformed tool calls without dispatching tools" do
    for event <- [
          %{type: "response.created"},
          %{type: "response.output_item.added", item: %{type: "function_call", name: "x"}}
        ] do
      adapter = fn _ -> respond(200, sse([event])) end
      assert {:error, error} = ChatClient.complete([], @tools, [model: @model] ++ stub(adapter))
      assert error =~ @model
    end
  end

  test "maps HTTP errors to a readable string naming the model and status" do
    adapter = fn _request ->
      respond(400, %{"error" => %{"message" => "tools are not supported"}})
    end

    assert {:error, message} = ChatClient.complete([], @tools, [model: @model] ++ stub(adapter))
    assert message =~ "LLM proxy returned HTTP 400 for model #{@model}: "
    assert message =~ "tools are not supported"
  end

  test "truncates long HTTP error bodies to 300 characters" do
    body = String.duplicate("x", 1_000)
    adapter = fn _request -> respond(422, body) end

    assert {:error, message} = ChatClient.complete([], @tools, [model: @model] ++ stub(adapter))

    assert message ==
             "LLM proxy returned HTTP 422 for model #{@model}: " <> String.slice(body, 0, 300)
  end

  test "reports an unreachable proxy" do
    adapter = fn _request -> HTTP.Test.transport_error(:econnrefused) end

    assert {:error, "LLM proxy unreachable: " <> reason} =
             ChatClient.complete([], @tools, [model: @model] ++ stub(adapter))

    assert reason =~ "connection refused"
  end

  test "returns the not-configured error when no model is set" do
    rows = :ets.lookup(@settings_table, "memory.llm_model")
    :ets.delete(@settings_table, "memory.llm_model")

    on_exit(fn -> if rows != [], do: :ets.insert(@settings_table, rows) end)

    adapter = fn _request -> flunk("request sent without a model") end

    assert {:error, "memory.llm_model not configured"} ==
             ChatClient.complete([], @tools, stub(adapter))
  end

  test "an explicit tool check uses only synthetic inputs and requires the expected call" do
    owner = self()

    for {tool, expected} <- [
          {"memory_probe", :ok},
          {"write_memory", {:error, :missing_tool_call}}
        ] do
      opts =
        stub(fn request ->
          body = Formata.JSON.decode!(IO.iodata_to_binary(request.body))
          send(owner, {:check, body})

          call = %{
            type: "function_call",
            id: "fc1",
            call_id: "tc1",
            name: tool,
            arguments: ~s({"ok":true})
          }

          respond(
            200,
            sse([
              %{
                type: "response.output_item.added",
                output_index: 0,
                item: %{call | arguments: ""}
              },
              %{
                type: "response.function_call_arguments.delta",
                item_id: "fc1",
                delta: call.arguments
              },
              %{type: "response.output_item.done", output_index: 0, item: call},
              %{type: "response.completed", response: %{status: "completed", output: [call]}}
            ])
          )
        end)

      assert ChatClient.check_tools(@model, opts) == expected

      assert_received {:check,
                       %{
                         "tools" => [%{"name" => "memory_probe"}],
                         "input" => [_],
                         "model" => @model
                       }}
    end

    assert {:error, :request_failed} =
             ChatClient.check_tools(@model, stub(fn _ -> respond(500, "sensitive details") end))
  end
end
