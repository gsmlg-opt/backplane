defmodule Backplane.HostProtocol do
  @moduledoc """
  Backplane's private ETF V1 envelope, selected by transport version 3.0.0.

  A connection calls `decode/2` synchronously, so it owns at most one decoder.
  Both parsing and validation run in a monitored process with a heap budget and
  an independent kill timer. These budgets supplement the complete message limit.
  They do not constitute a hard limit on off-heap allocations or BIF scheduling.

  Errors contain stable categories only. Payloads never appear in error values.
  """

  alias Backplane.HostProtocol.{BoundedDecoder, Limits, Validation}

  @type envelope :: %{
          join_ref: binary() | nil,
          ref: binary() | nil,
          topic: binary(),
          event: binary(),
          payload: map()
        }

  @spec encode(envelope()) :: {:ok, binary()} | {:error, atom()}
  def encode(envelope) do
    with :ok <- Validation.envelope(envelope),
         tuple = to_tuple(envelope),
         :ok <- check_size(:erlang.external_size(tuple, minor_version: 2)) do
      {:ok, :erlang.term_to_binary(tuple, minor_version: 2)}
    end
  end

  @doc "The full encoded size, including metadata, also returned for oversized valid input."
  @spec wire_size(envelope()) :: {:ok, non_neg_integer()} | {:error, atom()}
  def wire_size(envelope) do
    with :ok <- Validation.envelope(envelope) do
      {:ok, :erlang.external_size(to_tuple(envelope), minor_version: 2)}
    end
  end

  @doc "Check a candidate before refs are assigned, reserving both maximum length refs."
  @spec budget(binary(), binary(), map()) :: :ok | {:error, atom()}
  def budget(topic, event, payload) do
    reserved_ref = String.duplicate("r", Limits.max_ref_bytes())

    envelope = %{
      join_ref: reserved_ref,
      ref: reserved_ref,
      topic: topic,
      event: event,
      payload: payload
    }

    with {:ok, bytes} <- wire_size(envelope), do: check_size(bytes)
  end

  @spec fits?(binary(), binary(), map()) :: boolean()
  def fits?(topic, event, payload), do: budget(topic, event, payload) == :ok

  @spec decode(atom(), binary()) :: {:ok, envelope()} | {:error, atom()}
  def decode(opcode, bytes)

  def decode(:binary, bytes) when is_binary(bytes) do
    with :ok <- check_size(byte_size(bytes)),
         :ok <- check_prefix(bytes) do
      BoundedDecoder.run(fn -> decode_term(bytes) end)
    end
  end

  def decode(:binary, _bytes), do: {:error, :invalid_etf}
  def decode(_opcode, _bytes), do: {:error, :invalid_opcode}

  defp check_size(bytes) do
    if bytes <= Limits.max_message_bytes(), do: :ok, else: {:error, :message_too_large}
  end

  defp check_prefix(<<131, 80, _rest::binary>>), do: {:error, :compressed_etf}
  defp check_prefix(<<131, _rest::binary>>), do: :ok
  defp check_prefix(_bytes), do: {:error, :invalid_etf}

  defp decode_term(bytes) do
    case :erlang.binary_to_term(bytes, [:safe, :used]) do
      {_term, used} when used != byte_size(bytes) ->
        {:error, :trailing_bytes}

      {term, _used} ->
        from_tuple(term)
    end
  rescue
    ArgumentError -> {:error, :invalid_etf}
  end

  defp from_tuple({"bph", 1, join_ref, ref, topic, event, payload}) do
    envelope = %{join_ref: join_ref, ref: ref, topic: topic, event: event, payload: payload}
    with :ok <- Validation.envelope(envelope), do: {:ok, envelope}
  end

  defp from_tuple({magic, _version, _join_ref, _ref, _topic, _event, _payload})
       when magic != "bph",
       do: {:error, :invalid_magic}

  defp from_tuple({"bph", _version, _join_ref, _ref, _topic, _event, _payload}),
    do: {:error, :unsupported_version}

  defp from_tuple(_term), do: {:error, :invalid_envelope}

  defp to_tuple(envelope) do
    {"bph", 1, envelope.join_ref, envelope.ref, envelope.topic, envelope.event, envelope.payload}
  end
end
