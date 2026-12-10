defmodule Backplane.Admin.DashboardClientUsageLive do
  use Backplane.Admin, :live_view

  import Backplane.Admin.Components.UsageTimeRange, only: [usage_time_range: 1]

  alias Backplane.Admin.Components.{DataGrid, UsageTimeRange}
  alias Backplane.Clients
  alias Backplane.LLM.LogQuery, as: LlmLogQuery
  alias Backplane.MCP.LogQuery, as: McpLogQuery
  alias DuskmoonPhoenix.Component.DataDisplay.DataGrid, as: PhoenixGrid

  @grid_ids %{
    llm_rows: "client-llm-usage-table",
    tool_rows: "client-mcp-tools-table",
    rpc_rows: "client-mcp-rpc-table"
  }

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       current_path: "/dashboard/usage/clients",
       loading: true,
       clients: [],
       llm_rows: [],
       rpc_rows: [],
       tool_rows: [],
       idle_clients: [],
       usage_snapshot: nil,
       range: "today"
     )}
  end

  @impl true
  def handle_params(params, _uri, socket), do: {:noreply, load_usage(socket, params)}

  @impl true
  def handle_event(
        "client_usage_grid",
        %{"type" => type, "id" => id, "instanceId" => instance, "requestId" => request} = token,
        socket
      )
      when type in ["sync", "retry"] and is_binary(instance) and is_integer(request) and
             request > 0 do
    case Enum.find(@grid_ids, fn {_key, prefix} ->
           id == "#{prefix}-#{socket.assigns.usage_snapshot}"
         end) do
      {key, _prefix} when type == "retry" -> {:noreply, refresh_grid(socket, key, token)}
      {key, _prefix} -> {:noreply, push_rows(socket, key, token)}
      nil -> {:noreply, socket}
    end
  end

  def handle_event("client_usage_grid", _params, socket), do: {:noreply, socket}

  defp refresh_grid(socket, key, token) do
    {_, time_range} = UsageTimeRange.parse(socket.assigns.range)
    clients = sorted_clients()
    usage = fetch_tab_usage(socket.assigns.live_action, time_range)

    socket
    |> assign(:clients, clients)
    |> assign_tab_rows(socket.assigns.live_action, clients, usage)
    |> push_rows(key, token)
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      PhoenixGrid.push_snapshot(socket, token, 0, %{
        error: dgettext("errors", "Refresh unavailable"),
        loading: false
      })
  end

  defp push_rows(socket, key, token) do
    PhoenixGrid.push_snapshot(socket, token, 0, %{
      rows: Map.fetch!(socket.assigns, key),
      loading: false,
      error: nil
    })
  end

  defp load_usage(socket, params) do
    {range, time_range} = UsageTimeRange.parse(params["range"])
    clients = safe_call(&sorted_clients/0, [])
    usage = safe_call(fn -> fetch_tab_usage(socket.assigns.live_action, time_range) end, %{})

    socket
    |> assign(
      loading: false,
      range: range,
      clients: clients,
      usage_snapshot: System.unique_integer([:positive])
    )
    |> assign_tab_rows(socket.assigns.live_action, clients, usage)
  end

  defp sorted_clients, do: Enum.sort_by(Clients.list_clients(), &String.downcase(&1.name))
  defp fetch_tab_usage(:mcp, time_range), do: McpLogQuery.aggregate_by_client(time_range)
  defp fetch_tab_usage(_action, time_range), do: LlmLogQuery.aggregate_by_client(time_range)

  defp assign_tab_rows(socket, :mcp, clients, usage) do
    assign(socket,
      rpc_rows: client_rows(clients, usage, :rpc_methods),
      tool_rows: client_rows(clients, usage, :tools),
      idle_clients:
        clients_without_usage(clients, usage, &(&1.rpc_methods == [] and &1.tools == []))
    )
  end

  defp assign_tab_rows(socket, _llm, clients, usage) do
    assign(socket,
      llm_rows: client_rows(clients, usage, :models),
      idle_clients: clients_without_usage(clients, usage, &(&1.models == []))
    )
  end

  defp client_rows(clients, usage, key) do
    rows =
      for client <- clients,
          entry <- usage |> Map.get(client.id, %{}) |> Map.get(key, []) do
        entry
        |> Map.put(:client_name, client.name)
        |> Map.put(
          :client_status,
          if(client.active, do: nil, else: dgettext("common", "Inactive"))
        )
        |> format_grid_row(key)
      end

    Enum.with_index(rows, 1) |> Enum.map(fn {row, id} -> Map.put(row, :id, id) end)
  end

  defp format_grid_row(row, :models),
    do: Map.put(row, :input_tokens_label, format_input_tokens(row))

  defp format_grid_row(row, :rpc_methods) do
    label = dgettext("admin", "%{value} ms", value: format_number(row.avg_duration_ms))
    Map.put(row, :avg_duration_label, label)
  end

  defp format_grid_row(row, :tools), do: row

  defp clients_without_usage(clients, usage, empty?) do
    Enum.filter(clients, fn client ->
      case Map.fetch(usage, client.id) do
        {:ok, client_usage} -> empty?.(client_usage)
        :error -> true
      end
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="space-y-6">
      <div>
        <h1 class="text-2xl font-bold">{dgettext("admin", "Client Usage")}</h1>
        <p class="mt-1 text-sm text-on-surface-variant">{dgettext("admin", "LLM models and MCP operations used by each registered client.")}</p>
      </div>

      <div id="client-usage-tabs" class="tabs tabs-lifted" role="tablist">
        <.link
          :for={{action, label, path} <- [{:llm, "LLM", ~p"/dashboard/usage/clients"}, {:mcp, "MCP", ~p"/dashboard/usage/clients/mcp"}]}
          id={"client-usage-tab-#{action}"}
          patch={path <> "?" <> URI.encode_query(%{"range" => @range})}
          class={["tab", tab_action(@live_action) == action && "tab-active"]}
          role="tab"
          aria-selected={to_string(tab_action(@live_action) == action)}
        >
          {label}
        </.link>
      </div>

      <.usage_time_range id="client-usage-range" action={tab_path(@live_action)} selected={@range} />

      <div :if={@loading} class="text-sm text-on-surface-variant">{dgettext("admin", "Loading client usage...")}</div>
      <div :if={!@loading and @clients == []} class="text-sm text-on-surface-variant">
        {dgettext("admin", "No clients configured.")}
        <.link navigate={~p"/system/clients"} class="text-primary underline">{dgettext("user", "Manage clients")}</.link>
      </div>

      <section :if={!@loading and @clients != [] and tab_action(@live_action) == :llm} id="client-llm-usage" class="space-y-3">
        <div :if={@llm_rows == []} class="text-sm text-on-surface-variant">{dgettext("admin", "No LLM usage recorded in this range.")}</div>
        <.usage_grid :if={@llm_rows != []} id={grid_id(:llm_rows)} snapshot={@usage_snapshot} rows={@llm_rows} kind={:models} />
        <.idle_clients clients={@idle_clients} kind="LLM" />
      </section>

      <section :if={!@loading and @clients != [] and tab_action(@live_action) == :mcp} id="client-mcp-usage" class="space-y-6">
        <div :if={@tool_rows == [] and @rpc_rows == []} class="text-sm text-on-surface-variant">{dgettext("admin", "No MCP usage recorded in this range.")}</div>
        <div :if={@tool_rows != []} class="space-y-2">
          <h2 class="font-semibold">{dgettext("admin", "Tool Calls")}</h2>
          <.usage_grid id={grid_id(:tool_rows)} snapshot={@usage_snapshot} rows={@tool_rows} kind={:tools} />
        </div>
        <div :if={@rpc_rows != []} class="space-y-2">
          <h2 class="font-semibold">{dgettext("admin", "RPC Methods")}</h2>
          <.usage_grid id={grid_id(:rpc_rows)} snapshot={@usage_snapshot} rows={@rpc_rows} kind={:rpc_methods} />
        </div>
        <.idle_clients clients={@idle_clients} kind="MCP" />
      </section>
    </div>
    """
  end

  defp grid_id(key), do: Map.fetch!(@grid_ids, key)

  attr(:id, :string, required: true)
  attr(:snapshot, :integer, required: true)
  attr(:rows, :list, required: true)
  attr(:kind, :atom, required: true)

  defp usage_grid(assigns) do
    ~H"""
    <div id={@id} class="min-w-0">
      <.dm_data_grid
        id={"#{@id}-#{@snapshot}"}
        columns={usage_columns(@kind)}
        rows={@rows}
        density="compact"
        font_size={13}
        show_total
        selectable={false}
        row_actions={false}
        event="client_usage_grid"
        {DataGrid.pagination_attrs()}
        data-load-error={dgettext("errors", "Could not load the usage table. Reload the page to try again.")}
      />
    </div>
    """
  end

  defp usage_columns(kind) do
    client =
      text_column("client_name", dgettext("admin", "Client"), "client")
      |> Map.merge(%{pin: "left", width: 128})

    [client | metric_columns(kind)]
  end

  defp metric_columns(:models) do
    [
      text_column("model", dgettext("admin", "Model"), "code"),
      number_column("requests", dgettext("admin", "Requests")),
      number_column("input_tokens", dgettext("admin", "Input Tokens"), "input_tokens"),
      number_column("output_tokens", dgettext("admin", "Output Tokens"))
    ]
  end

  defp metric_columns(:tools) do
    [
      text_column("tool", dgettext("admin", "Tool"), "code"),
      number_column("requests", dgettext("admin", "Calls"))
    ]
  end

  defp metric_columns(:rpc_methods) do
    [
      text_column("method", dgettext("admin", "Method"), "code"),
      number_column("requests", dgettext("admin", "Requests")),
      number_column("avg_duration_ms", dgettext("admin", "Avg Duration"), "duration")
    ]
  end

  defp text_column(field, label, renderer) do
    %{
      id: field,
      field: field,
      label: label,
      valueType: "text",
      searchable: true,
      filter: %{control: "text", operators: ["contains", "eq"]},
      sort: %{},
      renderer: renderer,
      width: 200
    }
  end

  defp number_column(field, label, renderer \\ "number") do
    %{
      id: field,
      field: field,
      label: label,
      valueType: "number",
      filter: %{control: "number", operators: ["eq", "range"]},
      align: "right",
      sort: %{},
      renderer: renderer,
      width: 150
    }
  end

  attr(:clients, :list, required: true)
  attr(:kind, :string, required: true)

  defp idle_clients(assigns) do
    ~H"""
    <p :if={@clients != []} id="client-usage-idle" class="text-sm text-on-surface-variant">
      {dgettext("admin", "No %{kind} usage: %{clients}", kind: @kind, clients: Enum.map_join(@clients, ", ", & &1.name))}
    </p>
    """
  end

  defp tab_action(:mcp), do: :mcp
  defp tab_action(_action), do: :llm

  defp tab_path(:mcp), do: ~p"/dashboard/usage/clients/mcp"
  defp tab_path(_action), do: ~p"/dashboard/usage/clients"

  defp format_number(value) when is_integer(value) do
    value |> Integer.to_string() |> then(&Regex.replace(~r/\B(?=(\d{3})+(?!\d))/, &1, ","))
  end

  defp format_number(value), do: to_string(value || 0)

  defp format_input_tokens(%{input_tokens: input_tokens, cached_tokens: cached_tokens}) do
    percentage =
      if input_tokens > 0 do
        cached_tokens * 100 / input_tokens
      else
        0.0
      end

    "#{format_number(input_tokens)} / #{format_number(cached_tokens)} (#{:erlang.float_to_binary(percentage, decimals: 1)}%)"
  end

  defp safe_call(fun, default) do
    fun.()
  rescue
    _ -> default
  end
end
