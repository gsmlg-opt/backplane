defmodule Backplane.HostProtocol.Validation do
  @moduledoc false

  alias Backplane.HostProtocol.Limits

  @max_depth Limits.max_depth()
  @max_nodes Limits.max_nodes()

  def envelope(
        %{join_ref: join_ref, ref: ref, topic: topic, event: event, payload: payload} = envelope
      )
      when map_size(envelope) == 5 and is_map(payload) do
    with :ok <- reference(join_ref),
         :ok <- reference(ref),
         :ok <- text(topic, Limits.max_topic_bytes()),
         :ok <- text(event, Limits.max_event_bytes()),
         {:ok, _nodes} <- value(payload, 0, 0, [], raw_path(event, payload)) do
      :ok
    end
  end

  def envelope(_envelope), do: {:error, :invalid_envelope}

  defp reference(nil), do: :ok
  defp reference(value), do: text(value, Limits.max_ref_bytes())

  defp text(value, max) when is_binary(value) and byte_size(value) <= max do
    if String.valid?(value), do: :ok, else: {:error, :invalid_metadata}
  end

  defp text(_value, _max), do: {:error, :invalid_metadata}

  defp raw_path("api_request", %{"protocol" => "host_api.v2"}), do: ["body"]

  defp raw_path("api_response", %{"protocol" => "host_api.v2", "type" => "chunk"}),
    do: ["data"]

  defp raw_path("phx_reply", %{
         "status" => "ok",
         "response" => %{
           "ok" => true,
           "result" => %{"protocol" => "skill_bundle.v2", "encoding" => "binary"}
         }
       }),
       do: ["data", "result", "response"]

  defp raw_path(_event, _payload), do: nil

  defp value(_value, depth, _nodes, _path, _raw_path) when depth > @max_depth,
    do: {:error, :max_depth}

  defp value(_value, _depth, nodes, _path, _raw_path) when nodes >= @max_nodes,
    do: {:error, :max_nodes}

  defp value(value, _depth, nodes, _path, _raw_path)
       when is_integer(value) or is_float(value) or is_boolean(value) or is_nil(value),
       do: {:ok, nodes + 1}

  defp value(value, _depth, nodes, path, raw_path) when is_binary(value) do
    if path == raw_path or String.valid?(value),
      do: {:ok, nodes + 1},
      else: {:error, :invalid_payload_text}
  end

  defp value(%{__struct__: _module}, _depth, _nodes, _path, _raw_path),
    do: {:error, :invalid_payload_type}

  defp value(value, depth, nodes, path, raw_path) when is_map(value) do
    Enum.reduce_while(value, {:ok, nodes + 1}, fn {key, entry}, {:ok, count} ->
      with true <- is_binary(key) and String.valid?(key),
           {:ok, count} <- value(key, depth + 1, count, nil, nil),
           {:ok, count} <- value(entry, depth + 1, count, [key | path], raw_path) do
        {:cont, {:ok, count}}
      else
        false -> {:halt, {:error, :invalid_payload_key}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp value(value, depth, nodes, path, raw_path) when is_list(value),
    do: list(value, depth, nodes + 1, path, raw_path)

  defp value(_value, _depth, _nodes, _path, _raw_path), do: {:error, :invalid_payload_type}

  defp list([], _depth, nodes, _path, _raw_path), do: {:ok, nodes}

  defp list([head | tail], depth, nodes, path, raw_path) do
    with {:ok, nodes} <- value(head, depth + 1, nodes, [nil | path], raw_path) do
      list(tail, depth, nodes, path, raw_path)
    end
  end

  defp list(_improper, _depth, _nodes, _path, _raw_path), do: {:error, :invalid_payload_type}
end
