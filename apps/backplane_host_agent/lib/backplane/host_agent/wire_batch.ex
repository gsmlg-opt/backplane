defmodule Backplane.HostAgent.WireBatch do
  @moduledoc "Selects an unsent prefix against business and complete Channel message budgets."

  alias Backplane.HostAgent.MemoryProxy
  alias Backplane.HostProtocol
  alias Backplane.HostProtocol.Limits

  @encoding_errors ~w(message_too_large invalid_envelope invalid_metadata invalid_payload_key invalid_payload_text invalid_payload_type max_depth max_nodes)a

  def context(channel, explicit \\ nil)
  def context(_channel, {format, topic}), do: {format, topic}
  def context(channel, nil), do: MemoryProxy.wire_context(channel)

  @doc "The first unframeable row stays with its caller for a visible retained disposition."
  def select(items, event, payload, context, business_max \\ nil)

  def select([], _event, payload, _context, _business_max), do: {:ok, [], payload.([])}

  def select([first | _] = items, event, payload, context, business_max) do
    build = fn rows ->
      message = payload.(rows)
      with :ok <- check(context, event, message, business_max), do: {:ok, rows, message}
    end

    case build.(items) do
      {:ok, _, _} = batch ->
        batch

      {:error, reason} when length(items) == 1 ->
        {:blocked, hd(items), reason}

      {:error, _reason} ->
        case build.([first]) do
          {:ok, _, _} = first_batch -> prefix(items, build, 1, length(items), first_batch)
          {:error, reason} -> {:blocked, first, reason}
        end
    end
  end

  # Every additional frozen row contributes nodes and bytes. Large batches
  # usually fit in a single pass, and an oversize candidate needs O(log n) probes.
  defp prefix(_items, _build, low, high, best) when high - low <= 1, do: best

  defp prefix(items, build, low, high, best) do
    n = div(low + high, 2)

    case build.(Enum.take(items, n)) do
      {:ok, _, _} = batch -> prefix(items, build, n, high, batch)
      {:error, _} -> prefix(items, build, low, n, best)
    end
  end

  def check(context, event, payload, business_max \\ nil) do
    with :ok <- business_budget(payload, business_max), do: wire_budget(context, event, payload)
  end

  def encoding_error?(reason), do: reason in @encoding_errors

  @doc "Whether a retained reason identifies a wire encoding failure."
  def encoding_reason?(value), do: Enum.any?(@encoding_errors, &(reason(&1) == value))

  def reason(reason) when reason in @encoding_errors, do: "wire_" <> Atom.to_string(reason)
  def reason(:business_limit), do: "negotiated_batch_limit"

  defp business_budget(_payload, nil), do: :ok

  defp business_budget(payload, maximum) do
    if byte_size(Formata.JSON.encode!(payload)) <= maximum,
      do: :ok,
      else: {:error, :business_limit}
  end

  defp wire_budget({"etf_v1", topic}, event, payload) do
    HostProtocol.budget(topic(topic), event, payload)
  end

  defp wire_budget({"json_v2", topic}, event, payload) do
    ref = String.duplicate("r", Limits.max_ref_bytes())
    bytes = byte_size(Formata.JSON.encode!([ref, ref, topic(topic), event, payload]))
    if bytes <= Limits.max_message_bytes(), do: :ok, else: {:error, :message_too_large}
  end

  defp topic(nil), do: String.duplicate("t", Limits.max_topic_bytes())
  defp topic(topic), do: topic
end
