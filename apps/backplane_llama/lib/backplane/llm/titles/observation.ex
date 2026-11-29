defmodule Backplane.LLM.Titles.Observation do
  @moduledoc false

  alias Backplane.AiProtocol.Response
  alias Backplane.LLM.{AccessEvent, UsageAccumulator}

  def usage(response, headers, metadata) do
    usage = if match?(%Response{}, response), do: response.usage

    %{
      input_tokens: usage && usage.input_tokens,
      output_tokens: usage && usage.output_tokens,
      total_tokens: total_tokens(usage),
      cached_tokens: usage && usage.cache_read_tokens,
      reasoning_tokens: usage && usage.reasoning_tokens,
      finish_reason: if(response, do: to_string(response.stop_reason)),
      provider_request_id: request_id(headers),
      observation_status: if(usage, do: usage.status, else: :unavailable),
      protocol_terminal: if(response, do: :complete, else: :incomplete),
      error_code: nil,
      error_type: nil,
      metadata: %{titles: metadata, observation: %{unavailable: is_nil(usage)}},
      ttft_ms: nil,
      stream_duration_ms: nil,
      stream_chunks: nil
    }
  end

  def failed_usage(protocol, response, metadata) do
    accumulator_protocol =
      case protocol do
        :openai_chat_completions -> :openai_json_body
        :openai_responses -> :openai_responses_body
        :anthropic_messages -> :anthropic_json_body
      end

    accumulator = UsageAccumulator.new(accumulator_protocol)

    try do
      UsageAccumulator.scan_chunk(accumulator, response.body)
      observed = UsageAccumulator.snapshot(accumulator, response.status, :eof)

      counters =
        Map.take(observed, [:input_tokens, :output_tokens, :cached_tokens, :reasoning_tokens])

      Map.merge(usage(nil, response.headers, metadata), counters)
    after
      UsageAccumulator.stop(accumulator)
    end
  end

  defp total_tokens(nil), do: nil
  defp total_tokens(%{native_total: total}) when is_integer(total), do: total

  defp total_tokens(%{input_tokens: input, output_tokens: output})
       when is_integer(input) and is_integer(output),
       do: input + output

  defp total_tokens(_), do: nil

  def finalize(access, conn, result, usage, response_bytes \\ nil) do
    {outcome, opts} =
      case result do
        {:ok, _} ->
          {:success, [status: 200]}

        {:error, error} ->
          outcome = if error.code == "cancelled", do: :cancelled, else: :error

          {outcome,
           [
             status: error.status,
             error_code: error.code,
             error_kind: error_kind(error.status),
             error_reason: error.code,
             diagnostics_reported: true
           ]}
      end

    AccessEvent.finalize(
      access,
      conn,
      outcome,
      opts ++ [observed_usage: usage, response_bytes: response_bytes]
    )
  end

  defp request_id(headers) do
    value =
      Enum.find_value(["x-request-id", "request-id", "anthropic-request-id"], fn name ->
        case Map.get(headers, name) do
          [value | _] -> value
          _ -> nil
        end
      end)

    if is_binary(value) and byte_size(value) <= 128 and
         Regex.match?(~r/\A[\x20-\x7E]+\z/, value),
       do: value
  end

  defp error_kind(status) when status in [400, 413, 415], do: "validation"
  defp error_kind(403), do: "forbidden"
  defp error_kind(429), do: "rate_limit"
  defp error_kind(504), do: "timeout"
  defp error_kind(_), do: "upstream_error"
end
