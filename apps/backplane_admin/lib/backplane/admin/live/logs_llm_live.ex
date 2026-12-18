defmodule Backplane.Admin.LogsLlmLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.Pagination, only: [pagination: 1]
  import Backplane.Admin.LogsComponents

  alias Backplane.LLM.LogQuery
  require Logger

  @grid_fields ~w(model outcome request_id trace_id provider_id)

  @impl true
  def mount(_params, _session, socket) do
    {category, detail?} = log_action(socket.assigns.live_action)
    {path, title} = log_section(category)

    {:ok,
     assign(socket,
       current_path: path,
       page_title: title,
       category: category,
       detail?: detail?,
       loading: true,
       records: [],
       record: nil,
       filters: %{},
       page: 1,
       page_size: page_size(),
       total: 0,
       error: nil
     )}
  end

  @impl true
  def handle_params(%{"id" => id}, _uri, %{assigns: %{detail?: true}} = socket) do
    load_detail(socket, id)
  end

  def handle_params(params, uri, socket) do
    socket = assign(socket, :pagination_refresh, JS.patch(uri, replace: true))

    case parse_llm_filters(params) do
      %{} = filters ->
        load_index(socket, params, filters)

      :error ->
        {:noreply,
         socket |> assign(loading: false, records: [], page: 1, total: 0) |> invalid_log_range()}
    end
  end

  @impl true
  def handle_event("copy_text", %{"text" => text}, socket) do
    {:noreply, push_event(socket, "copy-to-clipboard", %{text: text})}
  end

  def handle_event("grid_filter_logs", params, socket) do
    {:noreply, patch_grid_filters(socket, params, @grid_fields, ~w(outcome))}
  end

  def handle_event("log-page", params, socket) do
    {:noreply, patch_log_page(socket, params)}
  end

  @impl true
  def render(%{detail?: true} = assigns) do
    ~H"""
    <div>
      <div class="mb-4">
        <.link navigate={@current_path} class="inline-flex items-center gap-2 text-sm text-primary underline">
          <.dm_icon name="ui:arrow-left" class="size-4 shrink-0" />
          {dgettext("admin", "Back to %{logs}", logs: @page_title)}
        </.link>
      </div>

      <div :if={@error}>
        <.error_state title={dgettext("admin", "Record unavailable")} message={@error} />
      </div>

      <div :if={@record}>
        <h1 class="mb-4 text-2xl font-bold">{dgettext("admin", "LLM Request Detail")}</h1>

        <.dm_card variant="bordered" class="mb-6">
          <dl class="grid gap-3 text-sm sm:grid-cols-2">
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Model")}</dt><dd class="font-mono text-xs">{model_label(@record)}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Client")}</dt><dd>{client_label(@record) || "-"}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Outcome")}</dt><dd><.dm_badge variant={outcome_badge_variant(@record.outcome)}>{@record.outcome}</.dm_badge></dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("common", "Status")}</dt><dd>{@record.status || "-"}</dd></div>
            <div :if={@record.error_kind} id="llm-detail-error-kind"><dt class="text-on-surface-variant">{dgettext("admin", "Error Kind")}</dt><dd class="font-mono text-xs">{@record.error_kind}</dd></div>
            <div :if={@record.error_code} id="llm-detail-error-code"><dt class="text-on-surface-variant">{dgettext("admin", "Error Code")}</dt><dd class="font-mono text-xs">{@record.error_code}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Protocol")}</dt><dd>{protocol_label(@record.api_surface)}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Operation")}</dt><dd>{operation_label(@record.operation)}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Usage observation")}</dt><dd>{usage_observation(@record)}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Duration")}</dt><dd>{@record.duration_ms || "-"} ms</dd></div>
            <div id="llm-detail-ttft"><dt class="text-on-surface-variant"><.ttft_label /></dt><dd>{format_ttft(@record)}</dd></div>
            <div id="llm-detail-tokens-per-second"><dt class="text-on-surface-variant"><.tokens_per_second_label /></dt><dd>{format_tokens_per_second(@record)}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Tokens")}</dt><dd>{token_summary(@record)}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Payload")}</dt><dd>{payload_status(@record)}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Recorded")}</dt><dd><.local_time datetime={@record.inserted_at} /></dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Request ID")}</dt><dd><.copy_field label={dgettext("admin", "Request ID")} value={@record.request_id} /></dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Trace ID")}</dt><dd><.copy_field label={dgettext("admin", "Trace ID")} value={@record.trace_id} /></dd></div>
          </dl>

          <div :if={@record.error_reason} class="mt-4">
            <h3 class="text-sm font-semibold">{dgettext("common", "Error")}</h3>
            <pre class="mt-2 max-h-48 overflow-auto whitespace-pre-wrap break-words rounded-md bg-surface-container-high p-3 text-xs">{bounded_error(@record.error_reason)}</pre>
          </div>

          <div class="mt-4">
            <h3 class="text-sm font-semibold">{dgettext("admin", "Metadata")}</h3>
            <pre class="mt-2 max-h-48 overflow-auto whitespace-pre-wrap break-words rounded-md bg-surface-container-high p-3 text-xs">{metadata_summary(@record.metadata)}</pre>
          </div>
        </.dm_card>
      </div>
    </div>
    """
  end

  def render(assigns) do
    assigns = assign(assigns, :grid_fields, @grid_fields)

    ~H"""
    <div>
      <h1 class="mb-2 text-2xl font-bold">{@page_title}</h1>
      <p class="mb-4 text-sm text-on-surface-variant">{dgettext("admin", "Persisted LLM proxy access records.")}</p>

      <div :if={@loading}>
        <.loading_state />
      </div>

      <.error_state :if={@error} title={dgettext("admin", "Records unavailable")} message={@error} />

      <div :if={!@loading and !@error} id="llm-logs-table-scroll" class="min-w-0 w-full overflow-x-auto">
        <.admin_data_grid id="llm-logs-table" data={@records} pagination={false} filter_values={log_grid_filter_values(@filters, @grid_fields)} hover zebra>
          <:col :let={row} label={dgettext("admin", "Client")}>
            <.client_cell client={client_label(row)} source_ip={row.client_ip} id={"llm-log-client-#{row.id}"} />
          </:col>
          <:col :let={row} label={dgettext("admin", "Provider")}>{row.provider_name || "-"}</:col>
          <:col :let={row} label={dgettext("admin", "Model")} filter_field="model">
            <.link data-grid-value={row.requested_model || ""} navigate={@current_path <> "/" <> row.id} class="font-mono text-xs text-primary underline">
              {row.requested_model || "-"}
            </.link>
          </:col>
          <:col :let={row} label={dgettext("admin", "Resolved model")}>
            <code class="break-all text-xs">{row.resolved_model || "-"}</code>
          </:col>
          <:col :let={row} label={dgettext("admin", "Protocol")}>{protocol_label(row.api_surface)}</:col>
          <:col :let={row} label={dgettext("admin", "Operation")}>{operation_label(row.operation)}</:col>
          <:col :let={row} label={dgettext("admin", "Usage observation")}>{usage_observation(row)}</:col>
          <:col :let={row} label={dgettext("admin", "Outcome")} filter_field="outcome" filter_options={enum_options(~w(success error cancelled timeout))}>
            <.dm_badge variant={outcome_badge_variant(row.outcome)} size="sm">{row.outcome}</.dm_badge>
          </:col>
          <:col :let={row} label={dgettext("common", "Status")}>{row.status || "-"}</:col>
          <:col :let={row} label={dgettext("admin", "Duration")}>{row.duration_ms || "-"} ms</:col>
          <:col :let={row} label={dgettext("admin", "TTFT")} header={ttft_label(assigns)}>{format_ttft(row)}</:col>
          <:col :let={row} label={dgettext("admin", "T/S")} header={tokens_per_second_label(assigns)}>{format_tokens_per_second(row)}</:col>
          <:col :let={row} label={dgettext("admin", "Input Tokens")}>{format_token_count(row.input_tokens)}</:col>
          <:col :let={row} label={dgettext("admin", "Cached Tokens")}>{format_token_count(row.cached_tokens)}</:col>
          <:col :let={row} label={dgettext("admin", "Output Tokens")}>{format_token_count(row.output_tokens)}</:col>
          <:col :let={row} label={dgettext("admin", "Recorded")} filter_label={dgettext("admin", "Time range (UTC)")} filter_field="time_range" value_type="timestamp" filter_operators={["range"]}>
            <span data-grid-value={grid_timestamp(row.inserted_at)}><.local_time id={"llm-log-time-#{row.id}"} datetime={row.inserted_at} format="short" /></span>
          </:col>
          <:col :let={row} label={dgettext("admin", "Request ID")} filter_field="request_id" hidden class="hidden" label_class="hidden">{row.request_id}</:col>
          <:col :let={row} label={dgettext("admin", "Trace ID")} filter_field="trace_id" hidden class="hidden" label_class="hidden">{row.trace_id}</:col>
          <:col :let={row} label={dgettext("admin", "Provider ID")} filter_field="provider_id" hidden class="hidden" label_class="hidden">{row.provider_id}</:col>
        </.admin_data_grid>
      </div>

      <.pagination refresh_event={@pagination_refresh} :if={!@error} id="llm-logs-pagination" page={@page} page_size={@page_size} total={@total} event="log-page" />
    </div>
    """
  end

  defp log_action(:show), do: {:llm, true}
  defp log_action(:show_images), do: {:images, true}
  defp log_action(:show_audio), do: {:audio, true}
  defp log_action(:show_decisions), do: {:decisions, true}
  defp log_action(:show_embeddings), do: {:embeddings, true}
  defp log_action(:index), do: {:llm, false}
  defp log_action(category), do: {category, false}

  defp log_section(:images), do: {~p"/system/logs/images", dgettext("navigation", "Image Logs")}
  defp log_section(:audio), do: {~p"/system/logs/audio", dgettext("navigation", "Audio Logs")}

  defp log_section(:decisions),
    do: {~p"/system/logs/decisions", dgettext("navigation", "Decision Logs")}

  defp log_section(:embeddings),
    do: {~p"/system/logs/embeddings", dgettext("navigation", "Embedding Logs")}

  defp log_section(:llm), do: {~p"/system/logs/llm", dgettext("navigation", "LLM Logs")}

  defp load_index(socket, params, filters) do
    filters = Map.put(filters, :category, socket.assigns.category)
    total = LogQuery.count(filters)
    {page, page_size, offset} = log_page(params, total)
    records = LogQuery.list(filters, %{limit: page_size, offset: offset})

    {:noreply,
     assign(socket,
       loading: false,
       records: records,
       filters: filters,
       page: page,
       page_size: page_size,
       total: total,
       error: nil,
       record: nil
     )}
  rescue
    error ->
      Logger.warning("LLM logs query failed (#{inspect(error.__struct__)})")

      {:noreply,
       assign(socket,
         loading: false,
         records: [],
         total: 0,
         error: dgettext("errors", "Could not load logs.")
       )}
  end

  defp load_detail(socket, id) do
    category = if socket.assigns.category != :llm, do: socket.assigns.category

    with {:ok, id} <- Ecto.UUID.cast(id),
         %{} = record <- LogQuery.get(id, category) do
      {:noreply, assign(socket, loading: false, record: record, error: nil)}
    else
      _ ->
        {:noreply,
         assign(socket,
           loading: false,
           record: nil,
           error: dgettext("errors", "Record not found")
         )}
    end
  end

  defp token_summary(%{input_tokens: in_t, output_tokens: out_t} = record) do
    total = record.total_tokens || if(is_integer(in_t) and is_integer(out_t), do: in_t + out_t)

    case record.cached_tokens do
      nil ->
        dgettext("admin", "%{total} (%{input} input / %{output} output)",
          total: format_token_count(total),
          input: format_token_count(in_t),
          output: format_token_count(out_t)
        )

      cached ->
        dgettext("admin", "%{total} (%{input} input / %{cached} cached / %{output} output)",
          total: format_token_count(total),
          input: format_token_count(in_t),
          cached: format_token_count(cached),
          output: format_token_count(out_t)
        )
    end
  end

  defp model_label(%{requested_model: requested, resolved_model: resolved} = record)
       when is_binary(resolved) do
    canonical =
      case record.provider_name do
        provider when is_binary(provider) and provider != "" -> "#{provider}/#{resolved}"
        _ -> resolved
      end

    if requested in [nil, "", resolved, canonical],
      do: canonical,
      else: "#{canonical} (#{requested})"
  end

  defp model_label(%{requested_model: requested}), do: requested || "-"

  defp client_label(%{client_name: name}) when is_binary(name) and name != "", do: name
  defp client_label(%{client_id: client_id}) when is_binary(client_id), do: client_id
  defp client_label(_record), do: nil

  defp protocol_label("google_generate_content"), do: "Google GenerateContent"
  defp protocol_label("google_antigravity"), do: "Google Antigravity"
  defp protocol_label("openai_chat_completions"), do: "OpenAI Chat Completions"
  defp protocol_label("openai_responses"), do: "OpenAI Responses"
  defp protocol_label("openai_responses_ws"), do: "openai responses (ws)"
  defp protocol_label("anthropic_messages"), do: "Anthropic Messages"
  defp protocol_label(nil), do: dgettext("admin", "Unknown")
  defp protocol_label(value), do: value

  defp operation_label("load_code_assist"), do: dgettext("admin", "Load Code Assist")
  defp operation_label("onboard_user"), do: dgettext("admin", "Onboard User")
  defp operation_label("fetch_available_models"), do: dgettext("admin", "Fetch Available Models")
  defp operation_label("generate_content"), do: dgettext("admin", "Generate Content")

  defp operation_label("stream_generate_content"),
    do: dgettext("admin", "Stream Generate Content")

  defp operation_label("responses.websocket.handshake"),
    do: dgettext("admin", "Responses WS Handshake")

  defp operation_label("responses.websocket.create"), do: dgettext("admin", "Responses WS Create")
  defp operation_label("responses.websocket.close"), do: dgettext("admin", "Responses WS Close")
  defp operation_label(nil), do: dgettext("admin", "Unknown")
  defp operation_label(value), do: value

  defp usage_observation(%{metadata: metadata}) when is_map(metadata) do
    observation =
      Map.get(metadata, "protocol_observation") || Map.get(metadata, :protocol_observation)

    fallback = Map.get(metadata, "observation") || Map.get(metadata, :observation)

    case observation do
      observation when is_map(observation) ->
        observation_status =
          Map.get(observation, "observation_status") ||
            Map.get(observation, :observation_status)

        usage_status =
          Map.get(observation, "usage_status") || Map.get(observation, :usage_status)

        cond do
          observation_status in ["unavailable", :unavailable] ->
            dgettext("admin", "Unavailable")

          observation_status in ["incomplete", :incomplete] ->
            dgettext("admin", "Incomplete")

          usage_status in ["partial", :partial] ->
            dgettext("admin", "Incomplete")

          observation_status in ["complete", :complete] and
              usage_status in ["complete", :complete] ->
            dgettext("admin", "Complete")

          usage_status in ["not_applicable", :not_applicable] ->
            dgettext("admin", "Unavailable")

          true ->
            dgettext("admin", "Unknown")
        end

      _ ->
        if unavailable_observation?(fallback),
          do: dgettext("admin", "Unavailable"),
          else: dgettext("admin", "Unknown")
    end
  end

  defp usage_observation(_record), do: dgettext("admin", "Unknown")

  defp unavailable_observation?(observation) when is_map(observation) do
    Map.get(observation, "unavailable") == true or Map.get(observation, :unavailable) == true
  end

  defp unavailable_observation?(_observation), do: false

  # credo:disable-for-next-line Credo.Check.Design.TagTODO
  # TODO(upstream): duskmoon-dev/phoenix-duskmoon-ui#173
  # WORKAROUND(upstream): duskmoon-dev/phoenix-duskmoon-ui#173
  # Migrate these fallback spans to dm_tooltip; the installed release supports popovers.
  defp ttft_label(assigns) do
    ~H"""
    <span title={dgettext("admin", "Time from request start to first generated content.")} aria-label={dgettext("admin", "TTFT: Time from request start to first generated content.")} tabindex="0" class="cursor-help">
      {dgettext("admin", "TTFT")}
    </span>
    """
  end

  defp tokens_per_second_label(assigns) do
    ~H"""
    <span title={dgettext("admin", "Output tokens per second, measured from first generated content until the stream ends.")} aria-label={dgettext("admin", "T/S: Output tokens per second, measured from first generated content until the stream ends.")} tabindex="0" class="cursor-help">
      {dgettext("admin", "T/S")}
    </span>
    """
  end

  defp format_ttft(%{ttft_ms: ttft_ms} = record)
       when is_integer(ttft_ms) and ttft_ms >= 0 do
    if first_content_timing?(record), do: "#{ttft_ms} ms", else: "—"
  end

  defp format_ttft(_record), do: "—"

  defp format_tokens_per_second(
         %{output_tokens: tokens, stream_duration_ms: duration_ms} = record
       )
       when is_integer(tokens) and tokens >= 0 and is_integer(duration_ms) and duration_ms > 0 do
    if first_content_timing?(record),
      do: :erlang.float_to_binary(tokens * 1_000 / duration_ms, decimals: 1),
      else: "—"
  end

  defp format_tokens_per_second(_record), do: "—"

  defp first_content_timing?(%{
         stream: true,
         metadata: %{"timing" => %{"basis" => "first_content"}}
       }),
       do: true

  defp first_content_timing?(_record), do: false

  defp format_token_count(nil), do: "-"

  defp format_token_count(value) when is_integer(value) do
    value
    |> Integer.to_string()
    |> then(&Regex.replace(~r/\B(?=(\d{3})+(?!\d))/, &1, ","))
  end
end
