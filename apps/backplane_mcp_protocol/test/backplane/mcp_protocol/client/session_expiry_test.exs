defmodule Backplane.McpProtocol.Client.SessionExpiryTest do
  use ExUnit.Case, async: false

  import Plug.Conn

  alias Backplane.McpProtocol.Client
  alias Backplane.McpProtocol.MCP.Error
  alias Backplane.McpProtocol.Protocol
  alias Backplane.McpProtocol.Test.HTTPServer

  @moduletag capture_log: true
  @version "2025-06-18"

  setup_all do
    {:ok, _} = Application.ensure_all_started(:gaoxy_http)
    :ok
  end

  test "an expired cursor fails distinctly and discovery can restart on the same client" do
    {client, transport} =
      start_client([
        handshake("old"),
        {"tools/list", "old", %{"tools" => [], "nextCursor" => "second"}},
        {"tools/list", "old", {:cursor, "second", :not_found}},
        handshake("new"),
        {"tools/list", "new", {:cursor, nil, %{"tools" => []}}}
      ])

    assert :ok = Client.await_ready(client)
    assert {:ok, %{result: %{"nextCursor" => cursor}}} = Client.list_tools(client)
    assert {:error, %Error{reason: :session_expired}} = Client.list_tools(client, cursor: cursor)
    assert :ok = Client.await_ready(client)
    assert {:ok, %{result: %{"tools" => []}}} = Client.list_tools(client)
    assert Process.alive?(transport)
    assert :sys.get_state(client).pending_requests == %{}
  end

  for mode <- [:sync, :async] do
    test "an expired #{mode} tool call is never replayed" do
      {client, _} =
        start_client([
          handshake("old"),
          {"tools/call", "old", :not_found},
          handshake("new"),
          {"tools/list", "new", %{"tools" => []}}
        ])

      assert :ok = Client.await_ready(client)

      result =
        case unquote(mode) do
          :sync ->
            Client.call_tool(client, "write", %{})

          :async ->
            assert {:ok, handle} = Client.start_tool_call(client, "write", %{})
            Client.await_tool_call(handle, 2_000)
        end

      assert {:error, %Error{reason: :session_expired}} = result
      assert :ok = Client.await_ready(client)
      assert {:ok, _} = Client.list_tools(client)
    end
  end

  for {method, version} <- [{"initialize", @version}, {"server/discover", "2026-07-28"}] do
    test "a 404 on pinned #{method} fails negotiation without a retry" do
      {client, _} = start_client([{unquote(method), nil, :not_found}], version: unquote(version))

      assert {:error,
              %Error{reason: :send_failure, data: %{original_reason: {:http_error, 404, _}}}} =
               Client.await_ready(client)

      assert %{negotiation_status: :failed} = Client.get_protocol_info(client)
    end
  end

  test "auto resumes the negotiated legacy version without another modern probe" do
    {client, _} =
      start_client(
        [
          {"server/discover", nil, :not_found},
          {"initialize", nil, {:initialize, "old", Protocol.fallback_version()}},
          {"notifications/initialized", "old", :accepted},
          {"tools/list", "old", :not_found},
          handshake("new"),
          {"tools/list", "new", %{"tools" => []}}
        ],
        version: :auto
      )

    assert :ok = Client.await_ready(client)
    assert {:error, %Error{reason: :session_expired}} = Client.list_tools(client)
    assert :ok = Client.await_ready(client)

    assert %{protocol_preference: :auto, negotiated_version: @version} =
             Client.get_protocol_info(client)

    assert {:ok, _} = Client.list_tools(client)
  end

  test "a legacy server without a session keeps ordinary HTTP errors" do
    {client, _} =
      start_client([
        handshake(nil),
        {"tools/list", nil, :not_found},
        {"tools/list", nil, %{"tools" => []}}
      ])

    assert :ok = Client.await_ready(client)

    assert {:error,
            %Error{reason: :send_failure, data: %{original_reason: {:http_error, 404, _}}}} =
             Client.list_tools(client)

    assert {:ok, _} = Client.list_tools(client)
  end

  test "a 404 on the replacement initialized notification stops recovery" do
    {client, _} =
      start_client([
        handshake("old"),
        {"tools/list", "old", :not_found},
        {"initialize", nil, {:initialize, "new"}},
        {"notifications/initialized", "new", :not_found}
      ])

    assert :ok = Client.await_ready(client)
    assert {:error, %Error{reason: :session_expired}} = Client.list_tools(client)
    assert {:error, %Error{reason: :session_expired}} = Client.await_ready(client)

    assert %{negotiation_status: :failed, server_capabilities: nil} =
             Client.get_protocol_info(client)
  end

  test "a failed replacement initialize is terminal and leaves no session" do
    {client, _} =
      start_client([
        handshake("old"),
        {"tools/list", "old", :not_found},
        {"initialize", nil, :not_found}
      ])

    assert :ok = Client.await_ready(client)
    assert {:error, %Error{reason: :session_expired}} = Client.list_tools(client)

    assert {:error,
            %Error{reason: :send_failure, data: %{original_reason: {:http_error, 404, _}}}} =
             Client.await_ready(client)

    assert %{negotiation_status: :failed, negotiated_version: nil} =
             Client.get_protocol_info(client)
  end

  test "ordinary cancellation remains distinct and leaves the session ready" do
    {client, _} =
      start_client([
        handshake("old"),
        {"tools/call", "old", {:hold, self(), :accepted}},
        {"notifications/cancelled", "old", :accepted},
        {"tools/list", "old", %{"tools" => []}}
      ])

    assert :ok = Client.await_ready(client)
    assert {:ok, handle} = Client.start_tool_call(client, "write", %{})
    assert_receive {:waiting, server}, 1_000
    send(server, :resume)
    assert {:ok, %{local: :cancelled}} = Client.cancel_tool_call(handle, "intentional")
    assert {:error, %Error{reason: :request_cancelled}} = Client.await_tool_call(handle, 1_000)
    assert {:ok, _} = Client.list_tools(client)
  end

  test "a replacement session opens its own SSE stream and retires the old one" do
    owner = self()

    get = fn conn ->
      [session] = get_req_header(conn, "mcp-session-id")
      assert get_req_header(conn, "last-event-id") == []
      conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)
      send(owner, {:stream, session})
      receive do: (:close -> conn)
    end

    {client, transport} =
      start_client([handshake("old"), {"tools/list", "old", :not_found}, handshake("new")],
        get: get
      )

    assert :ok = Client.await_ready(client)
    assert_receive {:stream, "old"}, 1_000
    old_stream = :sys.get_state(transport).sse_task
    monitor = Process.monitor(old_stream)
    assert {:error, %Error{reason: :session_expired}} = Client.list_tools(client)
    assert :ok = Client.await_ready(client)
    assert_receive {:DOWN, ^monitor, :process, ^old_stream, _}, 1_000
    assert_receive {:stream, "new"}, 1_000
  end

  test "a slow replacement handshake does not block the expired caller" do
    {client, _} =
      start_client([
        handshake("old"),
        {"tools/list", "old", :not_found},
        {"initialize", nil, {:hold, self(), {:initialize, "new"}}},
        {"notifications/initialized", "new", :accepted}
      ])

    assert :ok = Client.await_ready(client)
    request = Task.async(fn -> Client.list_tools(client) end)
    assert_receive {:waiting, server}, 1_000

    try do
      assert {:ok, {:error, %Error{reason: :session_expired}}} = Task.yield(request, 500)
    after
      send(server, :resume)
    end

    assert :ok = Client.await_ready(client)
  end

  test "a late 404 cannot expire a replacement even when the server reuses its session ID" do
    {client, _} =
      start_client([
        handshake("old"),
        {"tools/list", "old", {:hold, self(), :not_found}},
        {"tools/list", "old", :not_found},
        handshake("old"),
        {"tools/list", "old", %{"tools" => []}}
      ])

    assert :ok = Client.await_ready(client)
    first = Task.async(fn -> Client.list_tools(client) end)
    assert_receive {:waiting, server}, 1_000
    assert {:error, %Error{reason: :session_expired}} = Client.list_tools(client)
    assert :ok = Client.await_ready(client)
    send(server, :resume)
    assert {:error, %Error{reason: :session_expired}} = Task.await(first)
    assert {:ok, _} = Client.list_tools(client)
  end

  defp handshake(session) do
    [
      {"initialize", nil, {:initialize, session}},
      {"notifications/initialized", session, :accepted}
    ]
  end

  defp start_client(steps, opts \\ []) do
    server = HTTPServer.open()
    script = start_supervised!({Agent, fn -> List.flatten(steps) end})
    if get = opts[:get], do: HTTPServer.expect(server, "GET", "/mcp", get)

    HTTPServer.expect(server, "POST", "/mcp", fn conn ->
      {:ok, body, conn} = read_body(conn)
      request = JSON.decode!(body)
      {method, session, reply} = Agent.get_and_update(script, &List.pop_at(&1, 0))
      assert request["method"] == method
      assert get_req_header(conn, "mcp-session-id") == List.wrap(session)
      if session, do: assert(get_req_header(conn, "mcp-protocol-version") == [@version])
      respond(conn, request, reply)
    end)

    start_supervised!(
      {Client,
       name: __MODULE__,
       transport_name: __MODULE__.Transport,
       transport:
         {:streamable_http,
          url: "http://127.0.0.1:#{server.port}/mcp", enable_sse: opts[:get] != nil},
       client_info: %{"name" => "expiry", "version" => "1"},
       protocol_version: Keyword.get(opts, :version, @version),
       timeout: 2_000}
    )

    {Process.whereis(__MODULE__), Process.whereis(__MODULE__.Transport)}
  end

  defp respond(conn, _request, :accepted), do: send_resp(conn, 202, "")
  defp respond(conn, _request, :not_found), do: send_resp(conn, 404, "not found")

  defp respond(conn, request, {:cursor, cursor, reply}) do
    assert get_in(request, ["params", "cursor"]) == cursor
    respond(conn, request, reply)
  end

  defp respond(conn, request, {:hold, owner, reply}) do
    send(owner, {:waiting, self()})
    assert_receive :resume, 3_000
    respond(conn, request, reply)
  end

  defp respond(conn, request, {:initialize, session}),
    do: respond(conn, request, {:initialize, session, @version})

  defp respond(conn, request, {:initialize, session, version}) do
    assert request["params"]["protocolVersion"] == version
    conn = if session, do: put_resp_header(conn, "mcp-session-id", session), else: conn

    respond(conn, request, %{
      "protocolVersion" => @version,
      "serverInfo" => %{"name" => "fixture", "version" => "1"},
      "capabilities" => %{"tools" => %{}}
    })
  end

  defp respond(conn, request, result) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(
      200,
      JSON.encode!(%{"jsonrpc" => "2.0", "id" => request["id"], "result" => result})
    )
  end
end
