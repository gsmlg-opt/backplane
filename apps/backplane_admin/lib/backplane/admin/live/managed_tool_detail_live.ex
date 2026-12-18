defmodule Backplane.Admin.ManagedToolDetailLive do
  @moduledoc """
  Detail page for a single managed service tool.

  Shows tool information, input schema, and a test runner to call
  the tool and display results.
  """

  use Backplane.Admin, :live_view

  @services [
    %{
      module: Backplane.Services.Image,
      name: "Image",
      prefix: "image",
      description: "Persistent image operations"
    },
    %{
      module: Backplane.Services.Day,
      name: "Day",
      prefix: "day",
      description: "Date/time utilities"
    },
    %{
      module: Backplane.Services.Web,
      name: "Web",
      prefix: "web",
      description: "Fetch HTTP(S) pages, search the web, and search X"
    },
    %{
      module: Backplane.Services.Math,
      name: "Math",
      prefix: "math",
      description: "Evaluate math expressions with the native math engine"
    }
  ]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       current_path: "/mcp/managed",
       loading: true,
       service: nil,
       tool: nil,
       schema_text: "{}",
       test_arguments: "{}",
       test_result: nil,
       test_error: nil,
       testing: false
     )}
  end

  @impl true
  def handle_params(%{"prefix" => prefix, "tool_name" => short_name}, _uri, socket) do
    full_name = "#{prefix}::#{short_name}"

    case find_service(prefix) do
      nil ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           dgettext("errors", "Unknown managed service: %{prefix}", prefix: prefix)
         )
         |> push_navigate(to: ~p"/mcp/managed")}

      service ->
        socket =
          assign(socket,
            current_path: "/mcp/managed/#{prefix}/tool/#{short_name}",
            test_arguments: sample_arguments(full_name)
          )

        {:noreply, load_tool(socket, service, full_name)}
    end
  end

  @impl true
  def handle_event("refresh_grid", _params, socket),
    do: {:noreply, load_tool(socket, socket.assigns.service, socket.assigns.tool.name)}

  def handle_event("run_test", %{"test" => %{"arguments" => arguments}}, socket) do
    tool = socket.assigns.tool

    with {:ok, decoded} <- decode_arguments(arguments),
         {:ok, result} <- call_tool(tool, decoded) do
      {:noreply,
       assign(socket,
         test_arguments: arguments,
         test_result: format_value(result),
         test_error: nil,
         testing: false
       )}
    else
      {:error, message} ->
        {:noreply,
         assign(socket,
           test_arguments: arguments,
           test_result: nil,
           test_error: to_string(message),
           testing: false
         )}
    end
  end

  def handle_event("clear_result", _params, socket) do
    {:noreply, assign(socket, test_result: nil, test_error: nil)}
  end

  # ── Private ────────────────────────────────────────────────────────────────

  defp load_tool(socket, service, full_name) do
    case find_tool(service.module.tools(), full_name) do
      nil ->
        socket
        |> put_flash(:error, dgettext("errors", "Unknown tool: %{name}", name: full_name))
        |> push_navigate(to: ~p"/mcp/managed")

      tool ->
        assign(socket,
          loading: false,
          service: service,
          tool: tool,
          schema_text: format_value(Map.get(tool, :input_schema, %{}))
        )
    end
  end

  defp find_service(prefix), do: Enum.find(@services, &(&1.prefix == prefix))

  defp find_tool(tools, full_name), do: Enum.find(tools, &(&1.name == full_name))

  defp decode_arguments(arguments) do
    case Formata.JSON.decode(arguments) do
      {:ok, decoded} when is_map(decoded) ->
        {:ok, decoded}

      {:ok, _} ->
        {:error, dgettext("errors", "Arguments must be a JSON object")}

      {:error, [error | _]} ->
        {:error,
         dgettext("errors", "Invalid JSON: %{message}", message: Exception.message(error))}
    end
  end

  defp call_tool(%{handler: handler}, arguments) when is_function(handler, 1) do
    case handler.(arguments) do
      {:ok, result} -> {:ok, result}
      {:error, %{message: message}} -> {:error, message}
      {:error, reason} -> {:error, inspect(reason)}
      other -> {:ok, other}
    end
  end

  defp call_tool(%{handler: handler}, _) when is_function(handler, 2),
    do: {:error, dgettext("errors", "Use an authenticated MCP client to call this tool.")}

  defp format_value(value) do
    Formata.JSON.encode!(value, pretty: true)
  rescue
    _ -> inspect(value, pretty: true, limit: :infinity)
  end

  defp sample_arguments("day::now"), do: format_value(%{"timezone" => "Etc/UTC"})

  defp sample_arguments("day::format"),
    do:
      format_value(%{
        "datetime" => "2026-05-11T00:00:00Z",
        "format" => "YYYY-MM-DD",
        "timezone" => "Etc/UTC"
      })

  defp sample_arguments("day::parse"), do: format_value(%{"input" => "2026-05-11T00:00:00Z"})

  defp sample_arguments("day::diff"),
    do:
      format_value(%{
        "from" => "2026-05-11T00:00:00Z",
        "to" => "2026-05-12T00:00:00Z",
        "unit" => "day"
      })

  defp sample_arguments("web::fetch"), do: format_value(%{"url" => "https://example.com"})

  defp sample_arguments("web::search"),
    do: format_value(%{"query" => "elixir programming language", "max_results" => 5})

  defp sample_arguments("web::x_search"),
    do: format_value(%{"query" => "What are people saying about xAI on X?"})

  defp sample_arguments("math::evaluate"), do: format_value(%{"expr" => "2 * (3 + 4)"})
  defp sample_arguments(_tool_name), do: "{}"

  defp schema_properties(tool) do
    tool
    |> Map.get(:input_schema, %{})
    |> Map.get("properties", %{})
    |> Enum.sort_by(fn {key, _} -> key end)
  end

  defp schema_required(tool) do
    tool
    |> Map.get(:input_schema, %{})
    |> Map.get("required", [])
    |> MapSet.new()
  end

  defp property_type(prop) do
    type = prop["type"] || "any"

    cond do
      prop["enum"] ->
        "#{type} (#{Enum.join(prop["enum"], ", ")})"

      prop["format"] ->
        "#{type} (#{prop["format"]})"

      prop["minimum"] && prop["maximum"] ->
        "#{type} [#{prop["minimum"]}..#{prop["maximum"]}]"

      true ->
        type
    end
  end

  # ── Template ────────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <div class="mb-6 flex items-center gap-3">
        <.dm_btn variant="link" size="sm" phx-click={JS.navigate(~p"/mcp/managed")}>
          <.dm_icon name="ui:arrow-left" class="size-4" />
          {dgettext("navigation", "Managed Services")}
        </.dm_btn>
        <div>
          <h1 class="text-2xl font-bold">{@tool.name}</h1>
          <p class="text-sm text-on-surface-variant">{@tool.description}</p>
        </div>
      </div>

      <div class="space-y-4">
        <%!-- Tool Info --%>
        <.dm_card variant="bordered">
          <:title>{dgettext("admin", "Tool Information")}</:title>
          <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
            <div>
              <h4 class="text-xs font-medium text-on-surface-variant mb-1">{dgettext("admin", "Full Name")}</h4>
              <code class="text-sm font-mono bg-surface-container-high px-2 py-1 rounded">{@tool.name}</code>
            </div>
            <div>
              <h4 class="text-xs font-medium text-on-surface-variant mb-1">{dgettext("admin", "Service")}</h4>
              <div class="flex items-center gap-2">
                <span class="text-sm">{@service.name}</span>
                <.dm_badge variant="ghost" size="sm">{@service.prefix}::</.dm_badge>
              </div>
            </div>
            <div class="md:col-span-2">
              <h4 class="text-xs font-medium text-on-surface-variant mb-1">{dgettext("admin", "Description")}</h4>
              <p class="text-sm">{@tool.description}</p>
            </div>
          </div>
        </.dm_card>

        <%!-- Input Schema --%>
        <.dm_card variant="bordered">
          <:title>{dgettext("admin", "Input Schema")}</:title>
          <div class="space-y-4">
            <%!-- Properties table --%>
            <.enhance_data_grid id="managed-tool-schema-grid" :if={schema_properties(@tool) != []} class="overflow-x-auto">
              <table class="w-full text-sm">
                <thead>
                  <tr class="border-b border-outline-variant">
                    <th class="text-left py-2 pr-4 text-xs font-medium text-on-surface-variant">{dgettext("admin", "Parameter")}</th>
                    <th class="text-left py-2 pr-4 text-xs font-medium text-on-surface-variant">{dgettext("admin", "Type")}</th>
                    <th data-filter-options={JSON.encode!(enum_options([{true, dgettext("admin", "required")}, {false, dgettext("admin", "optional")}]))} class="text-left py-2 pr-4 text-xs font-medium text-on-surface-variant">{dgettext("admin", "Required")}</th>
                    <th class="text-left py-2 text-xs font-medium text-on-surface-variant">{dgettext("admin", "Description")}</th>
                  </tr>
                </thead>
                <tbody>
                  <tr
                    :for={{name, prop} <- schema_properties(@tool)}
                    class="border-b border-outline-variant/40"
                  >
                    <td class="py-2 pr-4">
                      <code class="font-mono text-xs bg-surface-container-high px-1.5 py-0.5 rounded">{name}</code>
                    </td>
                    <td class="py-2 pr-4 text-xs text-on-surface-variant font-mono">{property_type(prop)}</td>
                    <td data-grid-value={to_string(MapSet.member?(schema_required(@tool), name))} class="py-2 pr-4">
                      <.dm_badge
                        :if={MapSet.member?(schema_required(@tool), name)}
                        variant="warning"
                        size="sm"
                      >
                        {dgettext("admin", "required")}
                      </.dm_badge>
                      <span :if={not MapSet.member?(schema_required(@tool), name)} class="text-xs text-on-surface-variant">
                        {dgettext("admin", "optional")}
                      </span>
                    </td>
                    <td class="py-2 text-xs text-on-surface-variant">{prop["description"] || "—"}</td>
                  </tr>
                </tbody>
              </table>
            </.enhance_data_grid>

            <%!-- Raw JSON schema --%>
            <details class="group">
              <summary class="inline-flex cursor-pointer list-none items-center gap-1 text-xs text-on-surface-variant hover:text-on-surface transition-colors">
                {dgettext("admin", "Raw JSON Schema")}
                <.dm_icon name="ui:chevron-right" class="size-4 group-open:rotate-90" />
              </summary>
              <pre class="mt-2 overflow-x-auto rounded-md bg-surface-container-high p-4 text-sm"><code>{@schema_text}</code></pre>
            </details>
          </div>
        </.dm_card>

        <%!-- Test Runner --%>
        <.dm_card variant="bordered">
          <:title>
            <div class="flex items-center justify-between w-full">
              <span>{dgettext("admin", "Test Tool")}</span>
              <.dm_tooltip :let={tooltip_attrs} :if={@test_result || @test_error} content={dgettext("admin", "Clear results")} position="bottom">
                <.dm_btn {tooltip_attrs}
                  size="xs"
                  shape="circle"
                  variant="ghost"
                  aria-label={dgettext("admin", "Clear %{name} test results", name: @tool.name)}
                  phx-click="clear_result"
                >
                  <.dm_icon name="ui:close" class="w-4 h-4" />
                </.dm_btn>
              </.dm_tooltip>
            </div>
          </:title>
          <form id="tool-test-form" phx-submit="run_test" class="space-y-4">
            <div>
              <label class="block text-xs font-medium text-on-surface-variant mb-1">
                {dgettext("admin", "Arguments (JSON)")}
              </label>
              <.dm_textarea
                id="tool-test-arguments"
                name="test[arguments]"
                rows={8}
                value={@test_arguments}
                class="font-mono"
              />
            </div>
            <.dm_btn type="submit" variant="primary">
              <.dm_icon name="ui:play" class="w-4 h-4 mr-1" /> {dgettext("admin", "Call Tool")}
            </.dm_btn>
          </form>
        </.dm_card>

        <%!-- Error Result --%>
        <.dm_card :if={@test_error} variant="bordered">
          <:title>
            <div class="flex items-center gap-2">
              <.dm_icon name="ui:error-circle" class="w-5 h-5 text-error" />
              <span>{dgettext("common", "Error")}</span>
            </div>
          </:title>
          <p class="text-sm text-error">{@test_error}</p>
        </.dm_card>

        <%!-- Success Result --%>
        <.dm_card :if={@test_result} variant="bordered">
          <:title>
            <div class="flex items-center gap-2">
              <.dm_icon name="ui:check-circle" class="w-5 h-5 text-success" />
              <span>{dgettext("admin", "Result")}</span>
            </div>
          </:title>
          <pre class="overflow-x-auto rounded-md bg-surface-container-high p-4 text-sm"><code>{@test_result}</code></pre>
        </.dm_card>
      </div>
    </div>
    """
  end
end
