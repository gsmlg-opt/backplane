defmodule Backplane.LLM.Images.Observation do
  @moduledoc "Publishes a sanitized LLM access record for one terminal image execution."
  alias Backplane.Observability
  alias Backplane.Observability.{Context, Event}

  @operations %{"generate" => "images/generations", "edit" => "images/edits"}

  def stop(op, timing, counts) do
    if Observability.llm_write?() do
      context =
        Context.root(
          request_id: safe_label(op.authorization["request_id"]) || op.id,
          run_id: op.id
        )

      usage = op.usage || %{}
      duration = elapsed(op, timing)

      attrs = %{
        event_id: op.id,
        request_id: context.request_id,
        trace_id: context.trace_id,
        client_id: uuid(op.authorization["client_id"]),
        operation: Map.fetch!(@operations, op.action),
        api_surface: "mcp_images",
        provider_id: uuid(op.route["provider_id"]),
        provider_name: safe_label(op.route["provider"]),
        resolved_model: safe_label(op.route["model"]),
        provider_request_id: safe_label(op.request_id),
        attempt_count: if(op.submission_state == "not_attempted", do: 0, else: 1),
        duration_ms: count(duration),
        request_bytes: counts[:request_bytes],
        response_bytes: counts[:response_bytes],
        input_tokens: count(usage["input_tokens"]),
        output_tokens: count(usage["output_tokens"]),
        total_tokens: count(usage["total_tokens"]),
        cached_tokens: detail_count(usage["input_tokens_details"], "cached_tokens"),
        reasoning_tokens: detail_count(usage["output_tokens_details"], "reasoning_tokens"),
        outcome: outcome(op.status),
        error_kind: if(op.error_code, do: "image_operation"),
        error_code: safe_label(op.error_code),
        metadata: %{
          image: %{
            operation_id: op.id,
            backend: op.route["backend"],
            status: op.status,
            submission_state: op.submission_state,
            cancel_requested: not is_nil(op.cancel_requested_at),
            timing_source: if(timing == :recovered, do: "operation_lifetime", else: "worker"),
            usage_source: if(op.usage, do: "upstream", else: "unavailable")
          }
        }
      }

      Event.emit_stop(:llm_proxy, "request", context,
        event_id: op.id,
        measurements: %{duration_ms: duration, system_time: System.system_time()},
        attributes: Map.reject(attrs, fn {_k, v} -> is_nil(v) end)
      )
    end

    :ok
  end

  defp outcome("succeeded"), do: "success"
  defp outcome("cancelled"), do: "cancelled"
  defp outcome(_), do: "error"

  defp elapsed(_op, start) when is_integer(start),
    do: max(System.monotonic_time(:millisecond) - start, 0)

  defp elapsed(op, :recovered),
    do: max(DateTime.diff(op.updated_at, op.inserted_at, :millisecond), 0)

  defp safe_label(value) when is_binary(value) and byte_size(value) in 1..256 do
    if Regex.match?(~r/\A[A-Za-z0-9_.:\/-]+\z/, value), do: value
  end

  defp safe_label(_), do: nil

  defp uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp detail_count(%{} = details, field), do: count(details[field])
  defp detail_count(_, _), do: nil

  # llm_logs measures token counts with PostgreSQL integers. Unrepresentable
  # upstream counts still remain in the operation's durable usage payload.
  defp count(value) when is_integer(value) and value in 0..2_147_483_647, do: value
  defp count(_), do: nil
end
