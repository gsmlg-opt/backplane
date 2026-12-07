defmodule Backplane.LLM.OpenAI.LiveWebSocket do
  @moduledoc """
  Primary OpenAI Live WebSocket. The first session.start event selects the
  provider and model, so the downstream upgrade precedes the upstream dial.
  The established socket uses the same bounded transport as native Realtime.
  """

  @behaviour WebSock

  import Plug.Conn

  alias Backplane.LLM.AccessEvent
  alias Backplane.LLM.OpenAI.{RealtimeWebSocket, Request, Service}
  alias Backplane.LLM.OpenAI.RealtimeWebSocket.{Policy, Session, Socket}
  alias Relayixir.Proxy.WebSocket.Adapter

  # Gaoxy retains the callback state until the model is selected. Keep the
  # caller's bearer out of status inspection and crash reports during that wait.
  @derive {Inspect, only: [:timer, :error]}
  defstruct [:request, :access, :timer, :error]

  @start_timeout 15_000
  @routing_headers ~w(authorization x-api-key connection openai-safety-identifier x-client-request-id)

  def call(conn) do
    with true <- conn.query_string == "",
         :ok <- RealtimeWebSocket.upgrade_request(conn) do
      auth =
        Map.take(conn.assigns[:resource_auth] || %{}, [:kind, :resource, :subject, :client_id])

      request = %Plug.Conn{
        assigns: %{resource_auth: auth},
        req_headers: Enum.filter(conn.req_headers, fn {key, _} -> key in @routing_headers end),
        remote_ip: conn.remote_ip
      }

      state = %__MODULE__{
        request: request,
        access: AccessEvent.start(conn, "live.connection", :openai_live)
      }

      Adapter.upgrade(conn, __MODULE__, state,
        compress: false,
        timeout: 300_000,
        max_frame_size: Policy.max_message_bytes(),
        max_message_size: Policy.max_message_bytes(),
        callback_timeout: 20_000,
        close_timeout: 1_000,
        max_mailbox: 64,
        max_fragments: 1024,
        max_push_frames: 1
      )
    else
      false -> bad_request(conn, "unsupported_query")
      _ -> bad_request(conn, "invalid_upgrade")
    end
  end

  @impl true
  def init(state) do
    timer = Process.send_after(self(), :live_start_timeout, @start_timeout)
    {:ok, %{state | timer: timer}}
  end

  @impl true
  def handle_in({bytes, opcode: :text}, %{request: request} = state) do
    with :ok <- start_deadline(state.timer),
         {:ok, %{params: %{"type" => "session.start"}} = event} <-
           Request.parse(bytes, ["application/json"]),
         {:ok, model} <- Request.model(event, :live),
         {:ok, route} <- Service.resolve(:live, model),
         rewritten = Request.rewrite(event, :live, route.raw_model),
         true <- max(byte_size(bytes), byte_size(rewritten)) <= Policy.max_bytes(route),
         {:ok, session, _policy} <- RealtimeWebSocket.start_session(request, route, state.access) do
      Process.cancel_timer(state.timer)
      open_and_send(session, rewritten)
    else
      false ->
        reject_start(state, 1009, "Live start exceeds input limit")

      {:error, :rate_limited} ->
        reject_start(state, 1013, "Live session rate limited")

      {:error, :start_timeout} ->
        reject_start(state, 1008, "Live session.start timed out")

      {:ok, _other_event} ->
        reject_start(state, 1008, "Live session.start required")

      {:error, reason}
      when reason in [:invalid_json, :invalid_model, :principal_changed, :route_changed] ->
        reject_start(state, 1008, "Live session.start rejected")

      {:error, reason} when reason in [:model_unavailable, :ambiguous_model] ->
        reject_start(state, 1008, "Live model unavailable or ambiguous")

      _ ->
        reject_start(state, 1011, "Live upstream unavailable")
    end
  end

  def handle_in(_frame, %{request: _} = state),
    do: reject_start(state, 1003, "JSON text messages required")

  def handle_in(frame, state), do: Socket.handle_in(frame, state)

  defp start_deadline(timer) do
    if Process.read_timer(timer) == false, do: {:error, :start_timeout}, else: :ok
  end

  defp open_and_send(session, bytes) do
    state = %{session: session, protocol: "Live"}

    with {:ok, _metadata} <- Session.open(session),
         {:ok, state} <- Socket.init(state) do
      Socket.handle_in({bytes, opcode: :text}, state)
    else
      _ -> {:stop, :normal, {1011, "Live upstream unavailable"}, state}
    end
  end

  @impl true
  def handle_info(:live_start_timeout, %{request: _} = state),
    do: reject_start(state, 1008, "Live session.start timed out")

  def handle_info(_message, %{request: _} = state), do: {:ok, state}
  def handle_info(message, state), do: Socket.handle_info(message, state)

  @impl true
  defdelegate handle_control(message, state), to: Socket

  @impl true
  def terminate(_reason, %{request: request, access: access} = state) do
    Process.cancel_timer(state.timer)

    conn = %{request | status: 101}

    case state.error do
      nil ->
        AccessEvent.finalize(access, conn, :cancelled)

      {code, reason} ->
        AccessEvent.finalize(access, conn, :error,
          error_kind: if(code == 1011, do: :transport, else: :validation),
          error_code: "live_start_rejected",
          error_reason: reason
        )
    end
  end

  def terminate(reason, state), do: Socket.terminate(reason, state)

  defp reject_start(state, code, reason),
    do: {:stop, :normal, {code, reason}, %{state | error: {code, reason}}}

  defp bad_request(conn, code) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(400, Formata.JSON.encode!(%{error: %{type: "live_proxy_error", code: code}}))
  end
end
