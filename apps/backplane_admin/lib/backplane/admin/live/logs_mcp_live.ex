defmodule Backplane.Admin.LogsMcpLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.Pagination, only: [pagination: 1]
  import Backplane.Admin.LogsComponents

  alias Backplane.Admin.Components.GridQuery
  alias Backplane.MCP.LogQuery
  require Logger

  @grid_fields ~w(rpc_method operation outcome trace_id request_id auth_kind tool_name upstream_name)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       current_path: "/system/logs/mcp",
       loading: true,
       records: [],
       tool_call_labels: %{},
       record: nil,
       tool_calls: [],
       filters: %{},
       page: 1,
       page_size: page_size(),
       total: 0,
       error: nil
     )}
  end

  @impl true
  def handle_params(params, uri, socket) do
    socket = assign(socket, :pagination_refresh, JS.patch(uri, replace: true))

    case socket.assigns.live_action do
      :show -> load_detail(socket, params)
      _ -> load_index(socket, params)
    end
  end

  @impl true
  def handle_event("copy_text", %{"text" => text}, socket) do
    {:noreply, push_event(socket, "copy-to-clipboard", %{text: text})}
  end

  def handle_event("grid_filter_logs", params, socket) do
    {:noreply, patch_grid_filters(socket, params, @grid_fields, ~w(outcome auth_kind))}
  end

  def handle_event("log-page", params, socket) do
    {:noreply, patch_log_page(socket, params)}
  end

  def handle_event("tool-calls-page", params, %{assigns: %{record: %{id: id}}} = socket) do
    {:noreply, patch_log_page(socket, params, socket.assigns.filters, ~p"/system/logs/mcp/#{id}")}
  end

  def handle_event("filter_tool_calls", params, %{assigns: %{record: %{id: id}}} = socket) do
    filters =
      params
      |> GridQuery.filters(~w(tool_name), ~w(outcome))
      |> Map.put("page_size", socket.assigns.page_size)

    {:noreply, push_patch(socket, to: ~p"/system/logs/mcp/#{id}?#{filters}")}
  end

  @impl true
  def render(%{live_action: :show} = assigns) do
    ~H"""
    <div>
      <div class="mb-4">
        <.link navigate={~p"/system/logs/mcp"} class="inline-flex items-center gap-2 text-sm text-primary underline">
          <.dm_icon name="ui:arrow-left" class="size-4 shrink-0" />
          {dgettext("admin", "Back to MCP logs")}
        </.link>
      </div>

      <div :if={@error}>
        <.error_state title={dgettext("errors", "Record unavailable")} message={@error} />
      </div>

      <div :if={@record}>
        <h1 class="mb-4 text-2xl font-bold">{dgettext("admin", "MCP Request Detail")}</h1>

        <.dm_card variant="bordered" class="mb-6">
          <h2 class="font-semibold">{dgettext("admin", "Root request")}</h2>
          <dl class="mt-3 grid gap-3 text-sm sm:grid-cols-2">
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Operation")}</dt><dd>{@record.operation}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "RPC method")}</dt><dd class="font-mono text-xs">{@record.rpc_method || "-"}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Outcome")}</dt><dd><.dm_badge variant={outcome_badge_variant(@record.outcome)}>{@record.outcome}</.dm_badge></dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Duration")}</dt><dd>{dgettext("admin", "%{value} ms", value: @record.duration_ms || "-")}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Protocol")}</dt><dd>{@record.protocol_version || "-"}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Transport")}</dt><dd>{@record.transport || "-"}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Session")}</dt><dd class="font-mono text-xs">{@record.session_id || "-"}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Auth")}</dt><dd>{@record.auth_kind || "-"}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Client")}</dt><dd>{client_label(@record) || "-"}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "HTTP status")}</dt><dd>{@record.http_status || "-"}</dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Recorded")}</dt><dd><.local_time datetime={@record.inserted_at} /></dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Request ID")}</dt><dd><.copy_field label={dgettext("admin", "Request ID")} value={@record.request_id} /></dd></div>
            <div><dt class="text-on-surface-variant">{dgettext("admin", "Trace ID")}</dt><dd><.copy_field label={dgettext("admin", "Trace ID")} value={@record.trace_id} /></dd></div>
          </dl>

          <div :if={@record.error_message} class="mt-4">
            <h3 class="text-sm font-semibold">{dgettext("errors", "Error")}</h3>
            <pre class="mt-2 max-h-48 overflow-auto whitespace-pre-wrap break-words rounded-md bg-surface-container-high p-3 text-xs">{bounded_error(@record.error_message)}</pre>
          </div>

          <div class="mt-4">
            <h3 class="text-sm font-semibold">{dgettext("admin", "Metadata")}</h3>
            <pre class="mt-2 max-h-48 overflow-auto whitespace-pre-wrap break-words rounded-md bg-surface-container-high p-3 text-xs">{metadata_summary(@record.metadata)}</pre>
          </div>
        </.dm_card>

        <section>
          <h2 class="mb-3 text-lg font-semibold">{dgettext("admin", "Tool call timeline")}</h2>
          <div :if={@tool_calls == []} class="text-sm text-on-surface-variant">
            {dgettext("admin", "No child tool calls linked to this request.")}
          </div>
          <.admin_data_grid id="mcp-tool-calls-table" data={@tool_calls} pagination={false} filter_event="filter_tool_calls" filter_values={filter_query_params(@filters)} hover zebra>
            <:col :let={row} label={dgettext("admin", "Tool")} filter_field="tool_name">
              <span class="font-mono text-xs">{row.tool_name}</span>
            </:col>
            <:col :let={row} label={dgettext("admin", "Upstream")}>{row.upstream_name || "-"}</:col>
            <:col :let={row} label={dgettext("admin", "Outcome")} filter_field="outcome" filter_options={enum_options(~w(success error))}>
              <.dm_badge variant={outcome_badge_variant(row.outcome)} size="sm">{row.outcome}</.dm_badge>
            </:col>
            <:col :let={row} label={dgettext("admin", "Duration")}>{dgettext("admin", "%{value} ms", value: row.duration_ms || "-")}</:col>
            <:col :let={row} label={dgettext("admin", "Args hash")}>
              <span class="font-mono text-xs">{row.arguments_hash || "-"}</span>
            </:col>
            <:col :let={row} label={dgettext("admin", "Recorded")}>
              <.local_time id={"mcp-tool-time-#{row.id}"} datetime={row.inserted_at} format="short" />
            </:col>
          </.admin_data_grid>
          <.pagination refresh_event={@pagination_refresh} id="mcp-tool-calls-pagination" page={@page} page_size={@page_size} total={@total} event="tool-calls-page" />
        </section>
      </div>
    </div>
    """
  end

  def render(assigns) do
    assigns = assign(assigns, :grid_fields, @grid_fields)

    ~H"""
    <div>
      <h1 class="mb-2 text-2xl font-bold">{dgettext("admin", "MCP Logs")}</h1>
      <p class="mb-4 text-sm text-on-surface-variant">{dgettext("admin", "Persisted MCP root proxy access records.")}</p>

      <div :if={@loading}>
        <.loading_state />
      </div>

      <.error_state :if={@error} title={dgettext("admin", "Records unavailable")} message={@error} />

      <div :if={!@loading and !@error} id="mcp-logs-table-scroll" class="min-w-0 w-full overflow-x-auto">
        <.admin_data_grid id="mcp-logs-table" data={@records} pagination={false} filter_values={log_grid_filter_values(@filters, @grid_fields)} hover zebra>
          <:col :let={row} label={dgettext("admin", "Client")}>
            <.client_cell client={client_name(row)} source_ip={row.remote_ip} id={"mcp-log-client-#{row.id}"} />
          </:col>
          <:col :let={row} label={dgettext("admin", "Client version")}>{row.client_version || "-"}</:col>
          <:col :let={row} label={dgettext("admin", "Provider")} filter_field="upstream_name">{provider_label(row, @tool_call_labels)}</:col>
          <:col :let={row} label={dgettext("admin", "Method")} filter_field="rpc_method">
            <.link data-grid-value={row.rpc_method || ""} navigate={~p"/system/logs/mcp/#{row.id}"} class="font-mono text-xs text-primary underline">
              {row.rpc_method || row.operation}
            </.link>
          </:col>
          <:col :let={row} label={dgettext("admin", "Tool")} filter_field="tool_name">{tool_label(row, @tool_call_labels)}</:col>
          <:col :let={row} label={dgettext("admin", "Operation")} filter_field="operation">{row.operation}</:col>
          <:col :let={row} label={dgettext("admin", "Outcome")} filter_field="outcome" filter_options={enum_options(~w(success error))}>
            <.dm_badge variant={outcome_badge_variant(row.outcome)} size="sm">{row.outcome}</.dm_badge>
          </:col>
          <:col :let={row} label={dgettext("admin", "Auth")} filter_field="auth_kind" filter_options={enum_options(~w(oauth client_token open legacy))}>{row.auth_kind || "-"}</:col>
          <:col :let={row} label={dgettext("admin", "Duration")}>{dgettext("admin", "%{value} ms", value: row.duration_ms || "-")}</:col>
          <:col :let={row} label={dgettext("admin", "Recorded")} filter_label={dgettext("admin", "Time range (UTC)")} filter_field="time_range" value_type="timestamp" filter_operators={["range"]}>
            <span data-grid-value={grid_timestamp(row.inserted_at)}><.local_time id={"mcp-log-time-#{row.id}"} datetime={row.inserted_at} format="short" /></span>
          </:col>
          <:col :let={row} label={dgettext("admin", "Request ID")} filter_field="request_id" hidden class="hidden" label_class="hidden">{row.request_id}</:col>
          <:col :let={row} label={dgettext("admin", "Trace ID")} filter_field="trace_id" hidden class="hidden" label_class="hidden">{row.trace_id}</:col>
        </.admin_data_grid>
      </div>

      <.pagination refresh_event={@pagination_refresh} :if={!@error} id="mcp-logs-pagination" page={@page} page_size={@page_size} total={@total} event="log-page" />
    </div>
    """
  end

  defp load_index(socket, params) do
    case parse_mcp_filters(params) do
      %{} = filters ->
        load_index(socket, params, filters)

      :error ->
        {:noreply,
         socket |> assign(loading: false, records: [], page: 1, total: 0) |> invalid_log_range()}
    end
  end

  defp load_index(socket, params, filters) do
    total = LogQuery.count(filters)
    {page, page_size, offset} = log_page(params, total)
    records = LogQuery.list(filters, %{limit: page_size, offset: offset})

    tool_call_labels =
      LogQuery.tool_call_labels_by_request_ids(Enum.map(records, & &1.event_id))

    {:noreply,
     assign(socket,
       loading: false,
       records: records,
       tool_call_labels: tool_call_labels,
       filters: filters,
       page: page,
       page_size: page_size,
       total: total,
       error: nil,
       record: nil,
       tool_calls: []
     )}
  rescue
    error ->
      Logger.warning("MCP logs query failed (#{inspect(error.__struct__)})")

      {:noreply,
       assign(socket,
         loading: false,
         records: [],
         total: 0,
         error: dgettext("errors", "Could not load logs.")
       )}
  end

  defp load_detail(socket, %{"id" => id} = params) do
    case LogQuery.get(id) do
      nil ->
        {:noreply,
         assign(socket,
           loading: false,
           record: nil,
           error: dgettext("errors", "Record not found")
         )}

      record ->
        accepted = GridQuery.filters(params, ~w(tool_name), ~w(outcome))

        filters =
          for field <- [:tool_name, :outcome],
              value = accepted[to_string(field)],
              into: %{},
              do: {field, value}

        total = LogQuery.count_related_tool_calls(record, filters)
        {page, page_size, offset} = log_page(params, total)

        tool_calls =
          LogQuery.list_related_tool_calls(record, filters, %{limit: page_size, offset: offset})

        {:noreply,
         assign(socket,
           loading: false,
           record: record,
           tool_calls: tool_calls,
           filters: filters,
           page: page,
           page_size: page_size,
           total: total,
           error: nil
         )}
    end
  end

  defp client_label(%{client_name: name, client_version: version})
       when is_binary(name) and name != "" do
    if is_binary(version) and version != "", do: "#{name} #{version}", else: name
  end

  defp client_label(row), do: client_name(row)

  defp client_name(%{client_name: name}) when is_binary(name) and name != "", do: name
  defp client_name(%{client_id: client_id}), do: client_id

  defp provider_label(%{event_id: event_id}, tool_call_labels) do
    case get_in(tool_call_labels, [event_id, :providers]) || [] do
      [] -> "-"
      names -> Enum.join(names, ", ")
    end
  end

  defp tool_label(%{event_id: event_id}, tool_call_labels) do
    case get_in(tool_call_labels, [event_id, :tools]) || [] do
      [] -> "-"
      names -> Enum.join(names, ", ")
    end
  end
end
