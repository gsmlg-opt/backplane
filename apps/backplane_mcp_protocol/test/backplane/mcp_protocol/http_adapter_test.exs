defmodule Backplane.McpProtocol.HTTPAdapterTest do
  use ExUnit.Case, async: true

  alias Backplane.McpProtocol.HTTP

  defmodule Adapter do
    def request(owner, request, opts) do
      send(owner, {:adapter_request, request, opts})

      {:ok,
       %{
         status: 200,
         headers: [{"mcp-session-id", "local-session"}],
         body: "response",
         trailers: []
       }}
    end

    def stream_while(owner, request, acc, callback, opts) do
      send(owner, {:adapter_stream, request, opts})

      with {:cont, acc} <- callback.({:status, 200}, acc),
           {:cont, acc} <- callback.({:headers, [{"content-type", "text/event-stream"}]}, acc),
           {:cont, acc} <- callback.({:data, "data: notification\n\n"}, acc) do
        {:ok, acc}
      end
    end
  end

  test "buffered requests use the adapter with exact method, body, and protocol headers" do
    opts = [request_adapter: {Adapter, self()}, receive_timeout: 1234]

    for method <- [:post, :delete] do
      request =
        HTTP.build(
          method,
          "http://host-agent.invalid/mcp",
          %{"mcp-session-id" => "session", "mcp-protocol-version" => "2025-11-25"},
          "payload"
        )

      assert {:ok, %{headers: [{"mcp-session-id", "local-session"}], body: "response"}} =
               HTTP.follow_redirect(request, opts)

      assert_receive {:adapter_request, ^request, ^opts}
      assert {:ok, %{status: 200}} = HTTP.request(request, opts)
      assert_receive {:adapter_request, ^request, ^opts}
    end
  end

  test "GET streams use the adapter and preserve callback events" do
    request = HTTP.build(:get, "http://host-agent.invalid/mcp", %{"last-event-id" => "42"})
    opts = [request_adapter: {Adapter, self()}]
    callback = fn event, acc -> {:cont, [event | acc]} end

    assert {:ok,
            [
              {:data, "data: notification\n\n"},
              {:headers, [{"content-type", "text/event-stream"}]},
              {:status, 200}
            ]} = HTTP.stream_while(request, [], callback, opts)

    assert_receive {:adapter_stream, ^request, ^opts}
  end

  test "invalid adapters fail before opening any direct connection" do
    request = HTTP.build(:post, "http://127.0.0.1:1/mcp")
    opts = [request_adapter: {String, :invalid}]
    error = {:invalid_http_options, %{option: :request_adapter}}

    assert {:error, ^error} = HTTP.follow_redirect(request, opts)

    assert {:error, ^error, []} =
             HTTP.stream_while(request, [], fn _, acc -> {:cont, acc} end, opts)
  end
end
