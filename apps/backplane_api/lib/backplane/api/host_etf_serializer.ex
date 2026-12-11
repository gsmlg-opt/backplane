defmodule Backplane.Api.HostETFSerializer do
  @moduledoc "Phoenix adapter for the private host-agent ETF socket."
  @behaviour Phoenix.Socket.Serializer
  alias Backplane.HostProtocol
  alias Phoenix.Socket.{Broadcast, Message, Reply}

  @impl true
  def fastlane!(%Broadcast{} = msg), do: encode(nil, nil, msg.topic, msg.event, msg.payload)

  @impl true
  def encode!(%Message{event: "phx_error"} = msg),
    do: encode(msg.join_ref, msg.ref, msg.topic, msg.event, framework_payload(msg.payload))

  def encode!(%Message{} = msg),
    do: encode(msg.join_ref, msg.ref, msg.topic, msg.event, msg.payload)

  def encode!(%Reply{} = msg) do
    encode(msg.join_ref, msg.ref, msg.topic, "phx_reply", %{
      "status" => Atom.to_string(msg.status),
      "response" => framework_payload(msg.payload)
    })
  end

  @impl true
  def decode!(bytes, opts) do
    case HostProtocol.decode(opts[:opcode], bytes) do
      {:ok, fields} -> struct!(Message, fields)
      {:error, reason} -> reject!(:decode, reason, byte_size(bytes))
    end
  end

  defp encode(join_ref, ref, topic, event, payload) do
    fields = %{join_ref: join_ref, ref: ref, topic: topic, event: event, payload: payload}

    case HostProtocol.encode(fields) do
      {:ok, bytes} ->
        {:socket_push, :binary, bytes}

      {:error, :message_too_large} ->
        {:ok, bytes} = HostProtocol.wire_size(fields)
        reject!(:encode, :message_too_large, bytes)

      {:error, reason} ->
        reject!(:encode, reason, nil)
    end
  end

  # Phoenix constructs error replies locally with an atom-key reason.
  defp framework_payload(%{reason: reason} = payload) when map_size(payload) == 1,
    do: %{"reason" => reason}

  defp framework_payload(payload), do: payload

  defp reject!(operation, reason, bytes) do
    measurements = if is_integer(bytes), do: %{count: 1, bytes: bytes}, else: %{count: 1}

    :telemetry.execute([:backplane, :host_protocol, :error], measurements, %{
      operation: operation,
      reason: reason,
      version: 1
    })

    raise ArgumentError, "host-agent ETF v1 #{operation} rejected: #{reason}"
  end
end
