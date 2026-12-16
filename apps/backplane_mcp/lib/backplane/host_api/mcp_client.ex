defmodule Backplane.HostApi.McpClient do
  @moduledoc """
  Streamable HTTP adapter for a single revision of a Host Agent MCP service.
  Only the agent resolves the destination. A new revision requires a new session.
  """
  alias Backplane.HostApi.Transport
  alias Backplane.LLM.HostServices

  def request(context, request, opts) do
    initial = %{status: nil, headers: [], body: [], trailers: []}

    case stream_while(context, request, initial, &collect/2, opts) do
      {:ok, response} ->
        {:ok, %{response | body: response.body |> Enum.reverse() |> IO.iodata_to_binary()}}

      {:error, reason, _} ->
        {:error, reason}
    end
  end

  defp collect({:status, status}, acc), do: {:cont, %{acc | status: status}}
  defp collect({:headers, headers}, acc), do: {:cont, %{acc | headers: headers}}
  defp collect({:data, data}, acc), do: {:cont, %{acc | body: [data | acc.body]}}

  def stream_while(%{service_id: service_id, revision: revision}, request, acc, callback, opts) do
    timeout = min(Keyword.get(opts, :request_timeout, 15_000), 300_000)

    payload = %{
      "api" => "mcp",
      "method" => request.method |> to_string() |> String.upcase(),
      "headers" => Enum.map(request.headers, fn {key, value} -> [key, value] end),
      "body" => IO.iodata_to_binary(request.body || "")
    }

    with {:ok, service, _} <- HostServices.endpoint(service_id, :mcp),
         true <- service.revision == revision,
         {:ok, id} <-
           Transport.open(service.host_id, service_id, revision, payload, timeout: timeout) do
      monitor = Process.monitor(Transport)

      try do
        receive_frames(
          id,
          monitor,
          acc,
          callback,
          min(timeout, Keyword.get(opts, :receive_timeout, timeout))
        )
      after
        Process.demonitor(monitor, [:flush])
        Transport.cancel(id)
      end
    else
      false -> {:error, :host_service_changed, acc}
      {:error, reason} -> {:error, reason, acc}
    end
  catch
    :exit, _ -> {:error, :not_connected, acc}
  end

  defp receive_frames(id, monitor, acc, callback, timeout) do
    receive do
      {:host_api_frame, ^id, frame} ->
        case consume(frame, acc, callback) do
          {:cont, next} ->
            case Transport.ack(id) do
              :ok -> receive_frames(id, monitor, next, callback, timeout)
              {:error, reason} -> {:error, reason, next}
            end

          {:halt, next} ->
            {:ok, next}

          result ->
            Transport.ack(id)
            result
        end

      {:host_api_error, ^id, reason} ->
        {:error, reason, acc}

      {:DOWN, ^monitor, :process, _, _} ->
        {:error, :not_connected, acc}
    after
      timeout -> {:error, :timeout, acc}
    end
  end

  defp consume({:headers, status, headers}, acc, callback) do
    with {:cont, next} <- callback.({:status, status}, acc) do
      callback.({:headers, Enum.map(headers, fn [key, value] -> {key, value} end)}, next)
    end
  end

  defp consume({:chunk, bytes}, acc, callback), do: callback.({:data, bytes}, acc)
  defp consume(:done, acc, _), do: {:ok, acc}
  defp consume({:error, reason}, acc, _), do: {:error, reason, acc}
end
