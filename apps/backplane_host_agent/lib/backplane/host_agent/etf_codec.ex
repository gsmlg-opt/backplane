defmodule Backplane.HostAgent.ETFCodec do
  @moduledoc "Maps host-agent channel messages to wire-version 1 envelopes."
  @behaviour Phoenix.SocketClient.Codec
  alias Backplane.HostProtocol
  alias Phoenix.SocketClient.Message

  @impl true
  def encode(%Message{} = msg, _opts) do
    fields = Map.take(msg, [:join_ref, :ref, :topic, :event, :payload])

    case HostProtocol.encode(fields) do
      {:ok, bytes} -> {:ok, {:binary, bytes}}
      {:error, reason} -> reject(:encode, reason, encoded_size(fields, reason))
    end
  end

  @impl true
  def decode({opcode, bytes}, _opts) do
    case HostProtocol.decode(opcode, bytes) do
      {:ok, fields} -> {:ok, struct!(Message, fields)}
      {:error, reason} -> reject(:decode, reason, byte_size(bytes))
    end
  end

  defp encoded_size(fields, :message_too_large) do
    {:ok, bytes} = HostProtocol.wire_size(fields)
    bytes
  end

  defp encoded_size(_fields, _reason), do: nil

  defp reject(operation, reason, bytes) do
    measurements = if is_integer(bytes), do: %{count: 1, bytes: bytes}, else: %{count: 1}

    :telemetry.execute([:backplane, :host_protocol, :error], measurements, %{
      operation: operation,
      reason: reason,
      version: 1
    })

    {:error, reason}
  end
end
