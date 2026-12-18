defmodule Backplane.LLM.MemoryStream do
  @moduledoc """
  In-process downstream for the Memory agent. Deliver successful SSE chunks as
  they arrive instead of accumulating them in Plug's test connection. Keep
  ordinary JSON errors available to the caller.
  """

  alias Plug.Adapters.Test.Conn

  def first_token_timeout, do: :timer.minutes(10)
  def connection_timeout, do: :timer.hours(1)

  def attach(%{adapter: {Conn, state}} = conn, callback) do
    %{conn | adapter: {__MODULE__, Map.put(state, :on_chunk, callback)}}
  end

  def send_chunked(state, status, headers),
    do: Conn.send_chunked(Map.put(state, :status, status), status, headers)

  def chunk(%{status: 200} = state, data) do
    state.on_chunk.(IO.iodata_to_binary(data))
    {:ok, "", state}
  end

  def chunk(state, data), do: Conn.chunk(state, data)

  def send_resp(state, 200, _headers, body) do
    state.on_chunk.(IO.iodata_to_binary(body))
    {:ok, "", state}
  end

  def send_resp(state, status, headers, body), do: Conn.send_resp(state, status, headers, body)
  defdelegate get_peer_data(state), to: Conn
  defdelegate get_sock_data(state), to: Conn
  defdelegate get_http_protocol(state), to: Conn
end
