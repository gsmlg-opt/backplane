defmodule Backplane.LLM.AccessEvent do
  @moduledoc false

  alias Backplane.LLM.{Provider, ProviderApi, UsageAccumulator}
  alias Backplane.DiagnosticsClient.Integrations.Capture
  alias Backplane.Observability
  alias Backplane.Observability.{Context, Error, Event, Id}

  defstruct [
    :context,
    :event_id,
    :started_at_mono,
    :upstream_started_at_mono,
    :operation,
    :api_surface,
    :http_method,
    :path,
    :requested_model,
    :resolved_model,
    :provider,
    :provider_api,
    :provider_model_id,
    :provider_model_surface_id,
    :stream?,
    :request_bytes,
    :diagnostics_origin,
    :client_ip,
    :client_id,
    :usage_acc,
    :attempt_count
  ]

  @type t :: %__MODULE__{}

  @doc "Starts a root LLM proxy access lifecycle from the incoming connection."
  @spec start(Plug.Conn.t(), String.t(), atom()) :: t()
  def start(%Plug.Conn{} = conn, operation, api_surface) do
    context = Context.get(conn) || build_fallback_context(conn)
    raw_body = conn.assigns[:raw_body] || ""

    %__MODULE__{
      context: context,
      event_id: Id.generator().event_id(),
      started_at_mono: System.monotonic_time(:millisecond),
      operation: operation,
      api_surface: to_string(api_surface),
      http_method: conn.method,
      path: conn.request_path,
      client_ip: client_ip(conn),
      client_id: client_id(conn),
      request_bytes: byte_size(raw_body),
      diagnostics_origin: diagnostic_request?(conn),
      attempt_count: 1
    }
  end

  @audio_operations %{
    "audio.speech" => "/v1/audio/speech",
    "audio.transcriptions" => "/v1/audio/transcriptions"
  }
  @audio_labels ~w(requested_model resolved_model provider_name credential_ref provider_request_id)a
  @audio_ids ~w(provider_id provider_api_id provider_model_id provider_model_surface_id)a
  @audio_counts ~w(request_bytes response_bytes upstream_bytes input_characters usage_characters queue_ms probe_ms conversion_ms first_byte_ms upstream_ms)a
  @audio_formats ~w(mp3 opus aac flac wav pcm mp4 m4a mpeg mpga ogg webm)
  @audio_strategies ~w(native passthrough remux transcode)

  @doc "Creates an audio access record without retaining the connection or request body."
  def start_audio(%Plug.Conn{} = conn, operation) when is_map_key(@audio_operations, operation) do
    context = Context.get(conn) || Context.root()

    %__MODULE__{
      context:
        Context.root(
          request_id: safe_audio_label(context.request_id) || Id.request_id(),
          trace_id: safe_audio_label(context.trace_id) || Id.generator().trace_id()
        ),
      event_id: Id.generator().event_id(),
      started_at_mono: System.monotonic_time(:millisecond),
      operation: operation,
      api_surface: "openai_audio",
      http_method: "POST",
      path: Map.fetch!(@audio_operations, operation),
      client_id: safe_audio_label(client_id(conn)),
      client_ip: audio_client_ip(conn),
      attempt_count: 1
    }
  end

  @doc "Creates a separate preview execution record without a connection or payload."
  def start_audio_preview(operation) when operation in [:speech, :transcription] do
    %__MODULE__{
      context: Context.root(),
      event_id: Id.generator().event_id(),
      started_at_mono: System.monotonic_time(:millisecond),
      operation:
        if(operation == :speech, do: "audio.preview.speech", else: "audio.preview.transcriptions"),
      api_surface: "admin_audio_preview",
      http_method: "LIVEVIEW",
      path: "/llama/audio",
      attempt_count: 1
    }
  end

  @doc "Keeps only typed, bounded audio observation fields. Unknown keys are discarded."
  def sanitize_audio_fields(fields) when is_map(fields) do
    labels =
      for key <- @audio_labels,
          value = safe_audio_label(Map.get(fields, key)),
          value,
          into: %{},
          do: {key, value}

    ids =
      for key <- @audio_ids,
          value = safe_audio_label(Map.get(fields, key)),
          value,
          into: %{},
          do: {key, value}

    counts =
      for key <- @audio_counts,
          value = safe_audio_count(Map.get(fields, key)),
          value != nil,
          into: %{},
          do: {key, value}

    %{}
    |> Map.merge(labels)
    |> Map.merge(ids)
    |> Map.merge(counts)
    |> maybe_audio_value(
      :sample_rate,
      safe_audio_integer(Map.get(fields, :sample_rate), 1, 192_000)
    )
    |> maybe_audio_value(:channels, safe_audio_integer(Map.get(fields, :channels), 1, 8))
    |> maybe_audio_value(:audio_seconds, safe_audio_seconds(Map.get(fields, :audio_seconds)))
    |> maybe_audio_value(
      :input_format,
      safe_audio_enum(Map.get(fields, :input_format), @audio_formats)
    )
    |> maybe_audio_value(
      :output_format,
      safe_audio_enum(Map.get(fields, :output_format), @audio_formats)
    )
    |> maybe_audio_value(
      :strategy,
      safe_audio_enum(Map.get(fields, :strategy), @audio_strategies)
    )
    |> maybe_audio_value(:stream, if(is_boolean(Map.get(fields, :stream)), do: fields.stream))
    |> maybe_audio_value(
      :provider_dispatched,
      if(is_boolean(Map.get(fields, :provider_dispatched)), do: fields.provider_dispatched)
    )
    |> maybe_audio_value(
      :paid_uncertain,
      if(is_boolean(Map.get(fields, :paid_uncertain)), do: fields.paid_uncertain)
    )
  end

  @doc "Emits the audio terminal event through v2 even when persistence is disabled."
  def finalize_audio(%__MODULE__{} = state, fields, outcome, status, error_code)
      when outcome in [:success, :error, :cancelled, :timeout] do
    fields = sanitize_audio_fields(fields)
    duration_ms = max(System.monotonic_time(:millisecond) - state.started_at_mono, 0)
    status = if is_integer(status) and status in 100..599, do: status, else: nil
    error_code = safe_audio_label(error_code)

    record = %{
      operation: state.operation,
      api_surface: state.api_surface,
      http_method: state.http_method,
      path: state.path,
      request_id: state.context.request_id,
      trace_id: state.context.trace_id,
      client_id: state.client_id,
      client_ip: state.client_ip,
      event_id: state.event_id,
      requested_model: fields[:requested_model],
      resolved_model: fields[:resolved_model],
      provider_id: fields[:provider_id],
      provider_name: fields[:provider_name],
      provider_api_id: fields[:provider_api_id],
      provider_model_id: fields[:provider_model_id],
      provider_model_surface_id: fields[:provider_model_surface_id],
      provider_request_id: fields[:provider_request_id],
      status: status,
      outcome: to_string(outcome),
      error_kind: if(outcome == :success, do: nil, else: to_string(outcome)),
      error_code: if(outcome == :success, do: nil, else: error_code),
      stream: fields[:stream] || false,
      duration_ms: duration_ms,
      upstream_duration_ms: fields[:upstream_ms],
      ttft_ms: fields[:first_byte_ms],
      request_bytes: fields[:request_bytes],
      response_bytes: fields[:response_bytes],
      attempt_count: 1,
      metadata: %{audio: Map.drop(fields, (@audio_labels -- [:credential_ref]) ++ @audio_ids)}
    }

    Event.emit_stop(:llm_proxy, "request", state.context,
      event_id: state.event_id,
      measurements: %{duration_ms: duration_ms, system_time: System.system_time()},
      attributes: compact_record(record)
    )
  end

  defp maybe_audio_value(map, _key, nil), do: map
  defp maybe_audio_value(map, key, value), do: Map.put(map, key, value)

  defp safe_audio_label(value) when is_binary(value) and byte_size(value) in 1..128 do
    if String.valid?(value) and String.match?(value, ~r/\A[A-Za-z0-9][A-Za-z0-9._:\/-]*\z/),
      do: value
  end

  defp safe_audio_label(_), do: nil

  defp safe_audio_count(value) when is_integer(value) and value >= 0 and value <= 1_000_000_000,
    do: value

  defp safe_audio_count(_), do: nil
  defp safe_audio_seconds(value) when is_number(value) and value >= 0 and value <= 600, do: value
  defp safe_audio_seconds(_), do: nil

  defp safe_audio_integer(value, minimum, maximum)
       when is_integer(value) and value >= minimum and value <= maximum,
       do: value

  defp safe_audio_integer(_, _, _), do: nil

  defp safe_audio_enum(value, allowed) when is_atom(value),
    do: safe_audio_enum(Atom.to_string(value), allowed)

  defp safe_audio_enum(value, allowed) do
    if value in allowed, do: value
  end

  defp client_id(%Plug.Conn{assigns: %{resource_auth: %{client_id: client_id}}}) do
    client_id
  end

  defp client_id(%Plug.Conn{assigns: assigns}), do: assigns[:client_id]

  @spec put_requested_model(t(), String.t() | nil) :: t()
  def put_requested_model(%__MODULE__{} = state, model) do
    %{state | requested_model: model}
  end

  @spec put_resolution(
          t(),
          map() | Provider.t() | nil,
          String.t() | nil,
          ProviderApi.t() | nil,
          keyword()
        ) :: t()
  def put_resolution(%__MODULE__{} = state, provider, resolved_model, provider_api, opts \\ [])
      when is_binary(resolved_model) or is_nil(resolved_model) do
    %{
      state
      | provider: provider,
        resolved_model: resolved_model,
        provider_api: provider_api,
        provider_model_id: Keyword.get(opts, :provider_model_id),
        provider_model_surface_id: Keyword.get(opts, :provider_model_surface_id)
    }
  end

  @spec mark_stream(t()) :: t()
  def mark_stream(%__MODULE__{} = state) do
    protocol = accumulator_protocol(state)

    %{
      state
      | stream?: true,
        usage_acc: new_usage_accumulator(protocol, state.started_at_mono)
    }
  end

  @spec prepare_response_observation(t()) :: t()
  def prepare_response_observation(%__MODULE__{usage_acc: acc} = state) when is_pid(acc),
    do: state

  def prepare_response_observation(%__MODULE__{} = state) do
    case response_accumulator_protocol(state) do
      :openai_responses ->
        %{state | usage_acc: new_usage_accumulator(:openai_responses_body, state.started_at_mono)}

      protocol
      when protocol in [
             :openai_json_body,
             :anthropic_json_body,
             :google_generate_content_body,
             :google_count_tokens_body,
             :google_antigravity_body
           ] ->
        %{state | usage_acc: new_usage_accumulator(protocol, state.started_at_mono)}

      nil ->
        state
    end
  end

  @spec response_observation?(t()) :: boolean()
  def response_observation?(%__MODULE__{usage_acc: acc}), do: is_pid(acc)

  @spec mark_upstream_start(t()) :: t()
  def mark_upstream_start(%__MODULE__{} = state) do
    %{state | upstream_started_at_mono: System.monotonic_time(:millisecond)}
  end

  @spec scan_stream_chunk(t(), binary()) :: t()
  def scan_stream_chunk(%__MODULE__{usage_acc: acc} = state, chunk) when is_pid(acc) do
    UsageAccumulator.scan_chunk(acc, chunk)
    state
  end

  def scan_stream_chunk(%__MODULE__{} = state, _chunk), do: state

  @not_sent_error_reasons %{
    ":system_memory_pressure" => "system_memory_pressure",
    ":safety_sample_unavailable" => "safety_sample_unavailable",
    ":memory_hard_limit" => "memory_hard_limit",
    ":timeout" => "timeout",
    ":closed" => "closed",
    ":invalid_response_headers" => "invalid_response_headers",
    ":buffer_limit" => "buffer_limit"
  }

  @doc "Logs escaped proxy failures while preserving their original kind, reason and stack."
  @spec with_failure_logging(t(), Plug.Conn.t(), (-> result)) :: result when result: var
  def with_failure_logging(%__MODULE__{} = state, %Plug.Conn{} = conn, fun)
      when is_function(fun, 0) do
    fun.()
  catch
    kind, reason ->
      stack = __STACKTRACE__

      try do
        {failure_conn, opts} = failure_observation(conn, kind, reason)

        unless state.diagnostics_origin do
          Capture.report("exception", kind, reason, stack, diagnostic_context(state))
        end

        finalize(state, failure_conn, :error, Keyword.put(opts, :diagnostics_reported, true))
      after
        :erlang.raise(kind, reason, stack)
      end
  end

  defp failure_observation(_conn, :error, %Plug.Conn.WrapperError{
         conn: %Plug.Conn{} = conn,
         kind: kind,
         reason: reason
       }) do
    failure_observation(conn, kind, reason)
  end

  defp failure_observation(conn, :error, %{__exception__: true, __struct__: module} = exception)
       when is_atom(module) do
    status = Plug.Exception.status(exception)

    {conn,
     [
       status: failure_status(conn, status),
       error_kind: failure_error_kind(status),
       error_code: inspect(module),
       error_reason: failure_error_reason(exception)
     ]}
  end

  defp failure_observation(conn, kind, _reason) do
    code =
      case kind do
        :exit -> "proxy_exit"
        :throw -> "proxy_throw"
        :error -> "proxy_error"
      end

    {conn,
     [
       status: failure_status(conn, 500),
       error_kind: "internal",
       error_code: code,
       error_reason: code
     ]}
  end

  defp failure_status(%Plug.Conn{state: state, status: status}, _fallback)
       when state in [:sent, :chunked, :file] and is_integer(status),
       do: status

  defp failure_status(_conn, fallback), do: fallback

  defp failure_error_reason(%Plug.Conn.NotSentError{message: message}),
    do: Map.get(@not_sent_error_reasons, message, "proxy_exception")

  defp failure_error_reason(_exception), do: "proxy_exception"

  defp failure_error_kind(408), do: "timeout"
  defp failure_error_kind(status) when status in 400..499, do: "validation"
  defp failure_error_kind(_status), do: "internal"

  @doc "Finalizes a terminal proxy outcome and emits observability events."
  @spec finalize(t(), Plug.Conn.t(), atom(), keyword()) :: :ok
  def finalize(%__MODULE__{} = state, %Plug.Conn{} = conn, outcome, opts \\ []) do
    usage = stream_usage(state, conn, outcome, opts)
    {outcome, opts} = protocol_outcome(outcome, opts, usage)
    record = build_record(state, conn, outcome, opts, usage)
    measurements = build_measurements(state, usage)

    if outcome == :error and opts[:diagnostics_reported] != true and
         state.diagnostics_origin != true,
       do: diagnose_proxy_result(state, record)

    if Observability.llm_write?() do
      emit_v2(state, record, measurements, opts)
    else
      emit_legacy(state, conn, record, measurements)
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  after
    cleanup_usage_acc(state)
  end

  defp diagnose_proxy_result(state, record) do
    case record.error_kind do
      category when category in ["validation", "unauthorized", "forbidden"] ->
        :ok

      category ->
        error_class =
          if category in ["internal", "proxy_exception"],
            do: "software_defect",
            else: "upstream_failure"

        Capture.report(
          "provider_attempt",
          :error,
          :proxy_failure,
          [],
          Keyword.merge(diagnostic_context(state),
            code: record.error_code || "proxy_failure",
            error_class: error_class
          )
        )
    end
  end

  defp diagnostic_context(%{context: %Context{request_id: request, trace_id: trace}}) do
    [phase: "llm_proxy", request_id: request, trace_id: trace]
  end

  defp diagnostic_context(_), do: [phase: "llm_proxy"]

  defp diagnostic_request?(%Plug.Conn{remote_ip: peer} = conn)
       when peer in [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}] do
    with ["analysis"] <- Plug.Conn.get_req_header(conn, "x-backplane-diagnostics-origin"),
         [token] <- Plug.Conn.get_req_header(conn, "x-backplane-diagnostics-origin-token"),
         expected when is_binary(expected) and byte_size(expected) in 24..256 <-
           System.get_env("BACKPLANE_DIAGNOSTICS_ORIGIN_TOKEN"),
         true <- byte_size(token) == byte_size(expected) do
      :crypto.hash_equals(token, expected)
    else
      _ -> false
    end
  end

  defp diagnostic_request?(_conn), do: false

  defp emit_v2(%__MODULE__{} = state, record, measurements, opts) do
    error =
      case {record.outcome, Keyword.get(opts, :error_reason), Keyword.get(opts, :error)} do
        {outcome, reason, _} when outcome in ["error", "cancelled"] and not is_nil(reason) ->
          Error.normalize(reason,
            kind: record.error_kind,
            code: record.error_code,
            source: "llm_proxy"
          )

        {_, _, %{} = error} ->
          error

        _ ->
          nil
      end

    Event.emit_stop(:llm_proxy, "request", state.context,
      event_id: state.event_id,
      measurements: measurements,
      attributes: compact_record(record),
      error: error
    )
  end

  defp compact_record(record) do
    record
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp emit_legacy(%__MODULE__{} = state, conn, record, measurements) do
    provider_id =
      case state.provider do
        %Provider{id: id} -> id
        _ -> nil
      end

    if provider_id do
      :telemetry.execute(
        [:backplane, :llm, :request],
        Map.put(measurements, :latency_ms, record.duration_ms || measurements[:duration_ms] || 0),
        %{
          provider_id: provider_id,
          model: record.resolved_model || record.requested_model,
          status: record.status,
          stream: record.stream || false,
          input_tokens: record.input_tokens,
          output_tokens: record.output_tokens,
          client_ip: record.client_ip || client_ip(conn),
          error_reason: record.error_reason
        }
      )
    end
  end

  defp build_record(%__MODULE__{} = state, conn, outcome, opts, usage) do
    status = Keyword.get(opts, :status, conn.status)
    stream? = state.stream? || false
    duration_ms = duration_ms(state)
    upstream_duration_ms = upstream_duration_ms(state, duration_ms)

    %{
      event_id: state.event_id,
      request_id: state.context.request_id,
      trace_id: state.context.trace_id,
      client_id: state.client_id,
      client_ip: state.client_ip,
      operation: state.operation,
      api_surface: state.api_surface,
      http_method: state.http_method,
      path: state.path,
      provider_id: provider_id(state),
      provider_name: provider_name(state),
      provider_api_id: provider_api_id(state),
      provider_model_id: state.provider_model_id,
      provider_model_surface_id: state.provider_model_surface_id,
      requested_model: state.requested_model,
      resolved_model: state.resolved_model,
      status: status,
      outcome: outcome_string(outcome),
      error_kind: error_kind(outcome, opts),
      error_code: observation_error_code(usage, outcome, opts, status),
      error_reason: observation_error_reason(usage, error_reason(outcome, opts)),
      stream: stream?,
      duration_ms: duration_ms,
      upstream_duration_ms: upstream_duration_ms,
      ttft_ms: usage.ttft_ms,
      stream_duration_ms: usage.stream_duration_ms,
      stream_chunks: usage.stream_chunks,
      request_bytes: state.request_bytes,
      response_bytes: Keyword.get(opts, :response_bytes, response_bytes(conn)),
      input_tokens: usage.input_tokens,
      output_tokens: usage.output_tokens,
      total_tokens:
        Map.get_lazy(usage, :total_tokens, fn ->
          total_tokens(usage.input_tokens, usage.output_tokens)
        end),
      cached_tokens: usage.cached_tokens,
      reasoning_tokens: usage.reasoning_tokens,
      finish_reason: usage.finish_reason,
      provider_request_id: usage.provider_request_id,
      attempt_count: state.attempt_count || 1,
      metadata: client_metadata(conn, usage.metadata)
    }
  end

  defp build_measurements(%__MODULE__{} = state, usage) do
    duration_ms = duration_ms(state)

    base = %{
      duration_ms: duration_ms,
      system_time: System.system_time()
    }

    base
    |> maybe_put(:upstream_duration_ms, upstream_duration_ms(state, duration_ms))
    |> maybe_put(:ttft_ms, usage.ttft_ms)
    |> maybe_put(:stream_duration_ms, usage.stream_duration_ms)
    |> maybe_put(:stream_chunks, usage.stream_chunks)
  end

  defp stream_usage(%__MODULE__{usage_acc: acc, stream?: stream?}, conn, outcome, _opts)
       when is_pid(acc) do
    usage = UsageAccumulator.snapshot(acc, conn.status || 0, transport_reason(outcome))

    if stream? do
      usage
    else
      %{usage | ttft_ms: nil, stream_duration_ms: nil, stream_chunks: nil}
    end
  end

  defp stream_usage(_state, _conn, _outcome, opts) do
    case Keyword.fetch(opts, :observed_usage) do
      {:ok, usage} -> usage
      :error -> unobserved_usage(opts)
    end
  end

  defp unobserved_usage(opts) do
    {input, output} = Keyword.get(opts, :tokens, {nil, nil})

    %{
      input_tokens: input,
      output_tokens: output,
      cached_tokens: Keyword.get(opts, :cached_tokens),
      reasoning_tokens: Keyword.get(opts, :reasoning_tokens),
      finish_reason: Keyword.get(opts, :finish_reason),
      provider_request_id: Keyword.get(opts, :provider_request_id),
      observation_status: :unavailable,
      protocol_terminal: :incomplete,
      error_code: nil,
      error_type: nil,
      metadata: %{observation: %{unavailable: true}},
      ttft_ms: nil,
      stream_duration_ms: nil,
      stream_chunks: nil
    }
  end

  defp shared_responses?(%__MODULE__{
         api_surface: "openai_responses",
         path: path,
         provider: %Provider{}
       }) do
    not String.ends_with?(path, "/responses/compact")
  end

  defp shared_responses?(_), do: false

  defp accumulator_protocol(%__MODULE__{operation: "compact"}), do: :compact

  defp accumulator_protocol(%__MODULE__{api_surface: "google_generate_content"}),
    do: :google_generate_content

  defp accumulator_protocol(%__MODULE__{api_surface: "google_antigravity"}),
    do: :google_antigravity

  defp accumulator_protocol(state) do
    cond do
      is_binary(state.path) and String.ends_with?(state.path, "/responses/compact") ->
        :compact

      shared_responses?(state) ->
        :openai_responses

      true ->
        :legacy
    end
  end

  defp response_accumulator_protocol(state) do
    cond do
      shared_responses?(state) ->
        :openai_responses

      state.api_surface == "google_generate_content" and state.operation == "count_tokens" ->
        :google_count_tokens_body

      state.api_surface == "google_generate_content" ->
        :google_generate_content_body

      state.api_surface == "google_antigravity" ->
        :google_antigravity_body

      state.api_surface in ["openai_chat_completions", "openai"] ->
        :openai_json_body

      state.api_surface == "anthropic_messages" ->
        :anthropic_json_body

      true ->
        nil
    end
  end

  defp new_usage_accumulator(protocol, started_at_mono) do
    factory =
      Application.get_env(
        :backplane_llama,
        :usage_accumulator_factory,
        fn protocol -> UsageAccumulator.new(protocol, started_at_mono: started_at_mono) end
      )

    case factory.(protocol) do
      pid when is_pid(pid) -> pid
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp protocol_outcome(:success, opts, %{protocol_terminal: :failed} = usage) do
    {:error,
     opts
     |> Keyword.put_new(:error_kind, "upstream_error")
     |> Keyword.put_new(:error_code, usage.error_code || "responses_failed")
     |> Keyword.put_new(:error_reason, usage.error_type || "responses_failed")}
  end

  defp protocol_outcome(outcome, opts, _usage), do: {outcome, opts}

  defp transport_reason(:cancelled), do: :cancelled
  defp transport_reason(:error), do: :error
  defp transport_reason(_outcome), do: :eof

  defp observation_error_code(usage, outcome, opts, status) do
    fallback = error_code(outcome, opts, status)

    explicit_error? =
      outcome == :cancelled or
        Enum.any?([:error_kind, :error_code, :error_reason], &Keyword.has_key?(opts, &1))

    if explicit_error?, do: fallback, else: usage.error_code || fallback
  end

  defp observation_error_reason(%{error_type: type}, nil) when is_binary(type), do: type
  defp observation_error_reason(_, fallback), do: fallback

  defp build_fallback_context(conn) do
    request_id =
      conn.assigns[:request_id] ||
        conn |> Plug.Conn.get_req_header("x-request-id") |> List.first() ||
        Id.request_id()

    Context.root(request_id: request_id)
  end

  defp client_metadata(%Plug.Conn{private: %{backplane_internal: true}}, metadata),
    do: Map.put(metadata || %{}, "client_name", "[internal]")

  defp client_metadata(_conn, metadata), do: metadata

  defp client_ip(%Plug.Conn{private: %{backplane_internal: true}}), do: nil

  defp client_ip(conn) do
    case Plug.Conn.get_req_header(conn, "x-forwarded-for") do
      [ip | _] -> ip
      [] -> conn.remote_ip |> :inet.ntoa() |> to_string()
    end
  end

  defp audio_client_ip(conn) do
    [address | _] = :binary.split(client_ip(conn), ",")
    address = String.trim(address)

    case :inet.parse_strict_address(:binary.bin_to_list(address)) do
      {:ok, _} -> address
      {:error, :einval} -> conn.remote_ip |> :inet.ntoa() |> to_string()
    end
  end

  defp duration_ms(%__MODULE__{started_at_mono: start_ms}) when is_integer(start_ms) do
    System.monotonic_time(:millisecond) - start_ms
  end

  defp duration_ms(_), do: nil

  defp upstream_duration_ms(%__MODULE__{upstream_started_at_mono: start_ms}, _duration_ms)
       when is_integer(start_ms) do
    System.monotonic_time(:millisecond) - start_ms
  end

  defp upstream_duration_ms(_state, duration_ms), do: duration_ms

  defp provider_id(%{provider: %Provider{id: id}}), do: id
  defp provider_id(_), do: nil

  defp provider_name(%{provider: %Provider{name: name}}), do: name
  defp provider_name(_), do: nil

  defp provider_api_id(%{provider_api: %ProviderApi{id: id}}), do: id
  defp provider_api_id(_), do: nil

  defp response_bytes(%Plug.Conn{resp_body: body}) when is_binary(body), do: byte_size(body)
  defp response_bytes(_), do: nil

  defp total_tokens(input, output) when is_integer(input) and is_integer(output),
    do: input + output

  defp total_tokens(_, _), do: nil

  defp outcome_string(:success), do: "success"
  defp outcome_string(:error), do: "error"
  defp outcome_string(:cancelled), do: "cancelled"
  defp outcome_string(other) when is_binary(other), do: other
  defp outcome_string(other), do: to_string(other)

  defp error_kind(:success, _opts), do: nil
  defp error_kind(:cancelled, _opts), do: "client_disconnect"
  defp error_kind(_, opts), do: to_string(Keyword.get(opts, :error_kind, "internal"))

  defp error_code(:success, _opts, _status), do: nil

  defp error_code(:cancelled, opts, _status) do
    case Keyword.get(opts, :error_code) do
      nil -> "client_disconnect"
      code -> to_string(code)
    end
  end

  defp error_code(_, opts, status) do
    case Keyword.get(opts, :error_code) do
      nil -> if is_integer(status), do: to_string(status), else: nil
      code -> to_string(code)
    end
  end

  defp error_reason(:success, _opts), do: nil

  defp error_reason(_, opts) do
    case Keyword.get(opts, :error_reason) do
      nil -> nil
      reason when is_binary(reason) -> reason
      reason -> inspect(reason)
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp cleanup_usage_acc(%__MODULE__{usage_acc: acc}) when is_pid(acc) do
    UsageAccumulator.stop(acc)
  end

  defp cleanup_usage_acc(_), do: :ok
end
