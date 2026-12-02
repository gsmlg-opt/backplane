defmodule Backplane.LLM.Titles.Observation do
  @moduledoc false

  alias Backplane.AiProtocol.{OpenAIResponsesObserver, Response}
  alias Backplane.LLM.{AccessEvent, UsageAccumulator}

  @counter_keys [:input_tokens, :output_tokens, :cached_tokens, :reasoning_tokens]
  # The access log stores these counters in PostgreSQL integer columns.
  @max_counter 2_147_483_647

  def safe_conn(conn) do
    %Plug.Conn{
      method: conn.method,
      request_path: conn.request_path,
      remote_ip: conn.remote_ip,
      status: nil
    }
  end

  def usage(response, headers, metadata) do
    usage = if match?(%Response{}, response), do: response.usage

    %{
      input_tokens: log_counter(usage && usage.input_tokens),
      output_tokens: log_counter(usage && usage.output_tokens),
      total_tokens: log_counter(total_tokens(usage)),
      cached_tokens: log_counter(usage && usage.cache_read_tokens),
      reasoning_tokens: log_counter(usage && usage.reasoning_tokens),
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

  def failed_usage(protocol, %{headers: headers} = response, metadata) do
    fallback = usage(nil, headers, metadata)

    try do
      observed = body_usage(protocol, response)

      counters =
        @counter_keys
        |> Map.new(fn key -> {key, log_counter(observed[key])} end)
        |> Map.put(:total_tokens, log_counter(total_tokens(observed)))

      if Enum.any?(counters, fn {_key, value} -> is_integer(value) end) do
        Map.merge(
          %{
            fallback
            | observation_status: :partial,
              metadata: %{titles: metadata, observation: %{unavailable: false}}
          },
          counters
        )
      else
        fallback
      end
    catch
      _, _ -> fallback
    end
  end

  defp log_counter(value) when is_integer(value) and value in 0..@max_counter, do: value
  defp log_counter(_), do: nil

  defp body_usage(:openai_responses, %{status: status, body: body}),
    do: OpenAIResponsesObserver.observe_response(status, body)

  defp body_usage(protocol, %{body: body})
       when protocol in [:openai_chat_completions, :anthropic_messages],
       do: UsageAccumulator.json_body_usage(body)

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

  defp request_id(headers) when is_map(headers) do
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

  defp request_id(_), do: nil

  defp error_kind(status) when status in [400, 413, 415], do: "validation"
  defp error_kind(403), do: "forbidden"
  defp error_kind(429), do: "rate_limit"
  defp error_kind(504), do: "timeout"
  defp error_kind(_), do: "upstream_error"
end
