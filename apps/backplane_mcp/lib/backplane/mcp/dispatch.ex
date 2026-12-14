defmodule Backplane.MCP.Dispatch do
  @moduledoc """
  Executes Backplane's transport-independent MCP application operations.

  Results use JSON-ready string keys. Expected application failures are
  returned as semantic errors so each protocol transport can choose its own
  wire error codes and status behavior.
  """

  require Logger

  alias Backplane.Auth.Resources
  alias Backplane.Clients
  alias Backplane.DiagnosticsClient.Context, as: DiagnosticsContext
  alias Backplane.DiagnosticsClient.Integrations.Capture
  alias Backplane.MCP.{Info, ObservabilityContext, ToolAccessEvent}
  alias Backplane.McpProtocol.{Protocol, ToolNames}
  alias Backplane.Proxy.Upstream
  alias Backplane.Registry.{InputValidator, PromptRegistry, Tool, ToolRegistry}
  alias Backplane.Services.Diagnostics
  alias Backplane.Observability
  alias Backplane.Telemetry

  @type context :: %{
          required(:protocol_version) => String.t(),
          required(:scopes) => [String.t()],
          required(:auth) => map(),
          required(:client) => term(),
          optional(:observability) => ObservabilityContext.t(),
          optional(:deadline_ms) => integer()
        }

  @type error_reason ::
          :invalid_params
          | :not_found
          | :method_not_found
          | :insufficient_scope
          | :image_resource
          | :internal_error

  @type error :: {:error, error_reason(), String.t()}
  @type result :: {:ok, map()} | error()

  @doc "Executes one application-level MCP request."
  @spec execute(String.t(), map() | nil, context()) :: result()
  def execute(method, params, context) do
    with :ok <- validate_context(context) do
      do_execute(method, params, context)
    end
  rescue
    exception ->
      diagnose_dispatch(observability_context(context), :error, exception, __STACKTRACE__)

      Logger.warning("MCP application dispatch failed",
        method: method,
        failure: failure_category(exception)
      )

      internal_error()
  catch
    kind, reason ->
      diagnose_dispatch(observability_context(context), kind, reason, __STACKTRACE__)

      Logger.warning("MCP application dispatch failed",
        method: method,
        failure: failure_category({kind, reason})
      )

      internal_error()
  end

  @doc "Returns the registered tools visible to this request context."
  @spec visible_tools(context()) :: [Tool.t()] | error()
  def visible_tools(context) when is_map(context) do
    with :ok <- validate_context(context) do
      ToolRegistry.list_all()
      |> Enum.reject(&management_tool?(&1.name))
      |> Enum.filter(fn tool ->
        tool_in_scope?(tool.name, context) and
          Backplane.Services.Image.visible_tool?(tool, context.auth)
      end)
    end
  end

  def visible_tools(_context), do: internal_error()

  @doc "Resolve the wire name before scopes, task policy, argument checks and execution."
  def canonical_params(method, %{"name" => name} = params, tools)
      when method in ["tools/call", "tasks/create"] and is_binary(name) do
    case ToolNames.canonical(name, ToolRegistry.tool_name_compatibility?(), tools) do
      {:ok, canonical} -> {:ok, %{params | "name" => canonical}}
      :error -> {:error, :invalid_params, "Unknown or ambiguous tool"}
    end
  end

  def canonical_params(_method, params, _tools), do: {:ok, params}

  @doc "Executes a raw tool call without transport-level scope or argument validation."
  @spec call_tool(String.t(), map(), map(), ObservabilityContext.t() | nil, keyword()) ::
          {:ok, term()} | {:error, term()}
  def call_tool(name, args, auth \\ %{}, observability \\ nil, opts \\ [])
      when is_binary(name) and is_map(auth) and is_list(opts) do
    case {Observability.mcp_write?(), observability} do
      {true, %{}} ->
        ToolAccessEvent.span(name, args, observability, fn tool_context ->
          observability = Map.put(observability, :tool_context, tool_context)
          name |> ToolRegistry.resolve() |> execute_tool(name, args, auth, observability, opts)
        end)

      _legacy ->
        call_legacy_tool(name, args, auth, observability, opts)
    end
  end

  defp diagnose_dispatch(observability, kind, reason, stack) do
    fields = ObservabilityContext.audit_fields(observability)

    Capture.report("handled_error", kind, reason, stack,
      phase: "mcp_tool",
      request_id: fields[:request_id],
      trace_id: fields[:trace_id]
    )
  end

  defp observability_context(context) when is_map(context), do: Map.get(context, :observability)
  defp observability_context(_context), do: nil

  defp call_legacy_tool(name, args, auth, observability, opts) do
    Telemetry.span_tool_call(name, args, fn ->
      case name
           |> ToolRegistry.resolve()
           |> execute_tool(name, args, auth, observability, opts) do
        {:ok, result, _meta} -> {:ok, result}
        {:error, reason, _meta} -> {:error, reason}
      end
    end)
  end

  @doc false
  @spec validate_tool_call(map() | nil, context()) :: :ok | error()
  def validate_tool_call(params, context) do
    with :ok <- validate_context(context) do
      validate_tool_call_params(params, context)
    end
  end

  defp validate_tool_call_params(%{"name" => name} = params, context)
       when is_binary(name) and name != "" do
    if tool_in_scope?(name, context) do
      case validate_tool_request(params) do
        :ok -> :ok
        {:error, reason} -> {:error, :invalid_params, "Invalid params: #{reason}"}
      end
    else
      {:error, :insufficient_scope, "Tool '#{name}' is not in scope for this client"}
    end
  end

  defp validate_tool_call_params(_params, _context),
    do: {:error, :invalid_params, "Invalid params: 'name' is required"}

  defp tool_in_scope?("diagnostics::" <> _, %{auth: auth}), do: Diagnostics.allowed?(auth)
  defp tool_in_scope?(name, %{scopes: scopes}), do: Clients.scope_matches?(scopes, name)

  defp advertised_tools(context) do
    ToolNames.advertise(visible_tools(context), ToolRegistry.tool_name_compatibility?())
  end

  defp do_execute("tools/list", _params, context) do
    tools = Enum.map(advertised_tools(context), &tool_to_json(&1, context.protocol_version))
    {:ok, %{"tools" => tools}}
  end

  defp do_execute("tools/call", params, context) do
    with :ok <- validate_tool_call(params, context) do
      execute_validated_tool_call(params, context)
    end
  end

  defp do_execute("resources/list", _params, _context) do
    {:ok, %{"resources" => []}}
  end

  defp do_execute("resources/templates/list", _params, context) do
    {:ok, %{"resourceTemplates" => Backplane.Services.Image.resource_templates(context.auth)}}
  end

  defp do_execute("resources/read", %{"uri" => "backplane-image:" <> _ = uri}, context),
    do: Backplane.Services.Image.read_resource(uri, context.auth)

  defp do_execute("resources/read", %{"uri" => uri}, _context) when is_binary(uri),
    do: {:error, :not_found, "Resource not found: #{uri}"}

  defp do_execute("resources/read", _params, _context),
    do: {:error, :invalid_params, "Invalid params: 'uri' is required"}

  defp do_execute("prompts/list", _params, context) do
    {:ok, %{"prompts" => list_prompts(context.auth)}}
  end

  defp do_execute("prompts/get", params, context) do
    get_prompt(params || %{}, context.auth)
  end

  defp do_execute("completion/complete", %{"ref" => ref, "argument" => argument}, context)
       when is_map(ref) and is_map(argument) do
    completions = compute_completions(ref, argument, context)

    {:ok,
     %{
       "completion" => %{
         "values" => completions,
         "hasMore" => false,
         "total" => length(completions)
       }
     }}
  end

  defp do_execute("completion/complete", _params, _context),
    do: {:error, :invalid_params, "Invalid params: 'ref' and 'argument' are required"}

  defp do_execute(_method, _params, _context),
    do: {:error, :method_not_found, "Method not found"}

  defp execute_validated_tool_call(%{"name" => name} = params, context) do
    arguments = params["arguments"] || %{}
    Backplane.PubSubBroadcaster.broadcast_tools_call(:dispatched, %{tool: name})

    observability = observability_with_client(context)

    call_opts =
      case Map.get(context, :deadline_ms) do
        deadline_ms when is_integer(deadline_ms) -> [deadline_ms: deadline_ms]
        _missing -> []
      end

    case call_tool(name, arguments, context.auth, observability, call_opts) do
      {:ok, result} ->
        Backplane.PubSubBroadcaster.broadcast_tools_call(:completed, %{tool: name})
        {:ok, build_tool_call_result(name, result)}

      {:error, message} ->
        Backplane.PubSubBroadcaster.broadcast_tools_call(:failed, %{
          tool: name,
          reason: message
        })

        {:ok,
         %{
           "content" => [%{"type" => "text", "text" => format_error(message)}],
           "isError" => true
         }}
    end
  end

  defp validate_tool_request(%{"name" => "image::" <> _, "task" => _}) do
    {:error,
     "Image tools do not support task augmentation. Use image::get_result with the operation_id."}
  end

  defp validate_tool_request(%{"name" => name} = params),
    do: validate_tool_args(name, params["arguments"] || %{})

  # Image admission returns a versioned business error for invalid operation parameters.
  defp validate_tool_args("image::" <> _, args) when is_map(args), do: :ok

  defp validate_tool_args(name, arguments) do
    case ToolRegistry.lookup(name) do
      %{input_schema: schema} when is_map(schema) -> InputValidator.validate(arguments, schema)
      _other -> :ok
    end
  end

  defp validate_context(%{
         protocol_version: protocol_version,
         scopes: scopes,
         auth: auth,
         client: _client
       })
       when is_binary(protocol_version) and is_list(scopes) and is_map(auth) do
    if Enum.all?(scopes, &is_binary/1), do: :ok, else: internal_error()
  end

  defp validate_context(_context), do: internal_error()

  defp execute_tool(resolved, name, args, auth, observability, opts) do
    result = do_execute_tool(resolved, name, args, auth, observability, opts)
    diagnose_tool_result(result, name, observability)
    result
  end

  defp diagnose_tool_result({:error, reason, meta}, name, observability) do
    unless meta[:diagnostic_captured] do
      category = if meta.execution_kind == "upstream", do: "upstream_failure", else: "unknown"
      diagnose_tool(name, observability, reason, [], "tool_attempt", category)
    end
  end

  defp diagnose_tool_result({:ok, result, meta}, name, observability) when is_map(result) do
    if Map.get(result, "isError") == true or Map.get(result, :isError) == true do
      category = if meta.execution_kind == "upstream", do: "upstream_failure", else: "unknown"
      diagnose_tool(name, observability, :mcp_tool_error, [], "tool_attempt", category)
    end
  end

  defp diagnose_tool_result(_result, _name, _observability), do: :ok

  defp diagnose_tool("diagnostics::" <> _, _observability, _reason, _stack, _type, _class),
    do: :ignored

  defp diagnose_tool(name, observability, reason, stack, type, category) do
    fields = ObservabilityContext.audit_fields(observability)
    invocation = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    context = DiagnosticsContext.current()

    Capture.report(type, :error, reason, stack,
      phase: "mcp_tool",
      error_class: category,
      code: if(type == "exception", do: "error", else: "tool_failure"),
      occurrence_hint: get_in(context, ["correlation", "occurrence_hint"]) || invocation,
      subject: %{
        "operation_id" => name,
        "tool_invocation_id" => get_in(context, ["subject", "tool_invocation_id"]) || invocation
      },
      request_id: fields[:request_id],
      trace_id: fields[:trace_id]
    )
  rescue
    _ -> :ignored
  catch
    _, _ -> :ignored
  end

  defp do_execute_tool(
         {:upstream, upstream_pid, original_tool_name, timeout},
         name,
         args,
         _auth,
         observability,
         opts
       ) do
    upstream_prefix = upstream_prefix(name)

    case upstream_cache_ttl(name) do
      nil ->
        forward_upstream(
          upstream_pid,
          original_tool_name,
          name,
          args,
          timeout,
          "bypass",
          observability,
          opts
        )

      ttl_ms ->
        key = Backplane.Cache.KeyBuilder.upstream(upstream_prefix, name, args)

        case Backplane.Cache.get(key) do
          {:ok, cached} ->
            {:ok, cached,
             base_meta("upstream", name, timeout,
               original_tool_name: original_tool_name,
               cache_status: "hit",
               upstream_prefix: upstream_prefix,
               upstream_pid: upstream_pid
             )}

          :miss ->
            case forward_upstream(
                   upstream_pid,
                   original_tool_name,
                   name,
                   args,
                   timeout,
                   "miss",
                   observability,
                   opts
                 ) do
              {:ok, result, meta} ->
                Backplane.Cache.put(key, result, ttl_ms)
                {:ok, result, meta}

              other ->
                other
            end
        end
    end
  end

  defp do_execute_tool({:managed, handler}, name, args, auth, observability, _opts)
       when is_function(handler, 2) do
    execute_managed(name, observability, fn -> handler.(args, auth) end)
  end

  defp do_execute_tool({:managed, handler}, name, args, _auth, observability, _opts)
       when is_function(handler, 1) do
    execute_managed(name, observability, fn -> handler.(args) end)
  end

  defp do_execute_tool(:not_found, name, _args, _auth, _observability, _opts) do
    {:error, "Unknown tool: #{name}. Use tools/list to see available tools.",
     base_meta("unknown", name, nil)}
  end

  defp execute_managed(name, observability, call) do
    meta = base_meta("managed", name, nil)

    case managed_tool_result(call.(), name) do
      {:ok, result} -> {:ok, result, meta}
      {:error, reason} -> {:error, reason, meta}
    end
  rescue
    exception ->
      diagnose_tool(
        name,
        observability,
        exception,
        __STACKTRACE__,
        "exception",
        "software_defect"
      )

      {:error, managed_exception_message(name, exception),
       base_meta("managed", name, nil, diagnostic_captured: true)}
  end

  defp managed_exception_message("image::" <> _, _exception), do: "Image operation failed"

  defp managed_exception_message(name, exception),
    do: "Managed tool #{name} failed: #{Exception.message(exception)}"

  defp managed_tool_result({:ok, result}, _name), do: {:ok, result}

  defp managed_tool_result({:error, %{message: message}}, name),
    do: {:error, "Managed tool #{name} failed: #{message}"}

  defp managed_tool_result({:error, reason}, name) when is_binary(reason),
    do: {:error, "Managed tool #{name} failed: #{reason}"}

  defp managed_tool_result({:error, reason}, name),
    do: {:error, "Managed tool #{name} failed: #{inspect(reason)}"}

  defp forward_upstream(
         upstream_pid,
         original_tool_name,
         name,
         args,
         timeout,
         cache_status,
         observability,
         opts
       ) do
    upstream_prefix = upstream_prefix(name)
    deadline_ms = effective_upstream_deadline_ms(timeout, opts)

    meta =
      base_meta("upstream", name, timeout,
        original_tool_name: original_tool_name,
        cache_status: cache_status,
        upstream_prefix: upstream_prefix,
        upstream_pid: upstream_pid
      )

    if is_integer(deadline_ms) and deadline_ms <= System.monotonic_time(:millisecond) do
      Logger.warning("Upstream tool call failed",
        tool: name,
        original_tool: original_tool_name,
        failure: :timeout
      )

      {:error, "Tool #{name} failed: Upstream timeout", meta}
    else
      do_forward_upstream(
        upstream_pid,
        original_tool_name,
        name,
        args,
        timeout,
        observability,
        deadline_ms,
        meta
      )
    end
  end

  defp do_forward_upstream(
         upstream_pid,
         original_tool_name,
         name,
         args,
         timeout,
         observability,
         deadline_ms,
         meta
       ) do
    result =
      cond do
        observability && Map.get(observability, :tool_context) ->
          obs =
            %{
              context: observability.tool_context,
              tool_event_id: observability.mcp_request_id
            }
            |> maybe_put_deadline_ms(deadline_ms)

          Upstream.forward(upstream_pid, original_tool_name, args, timeout, obs)

        is_integer(deadline_ms) ->
          Upstream.forward(upstream_pid, original_tool_name, args, timeout,
            deadline_ms: deadline_ms
          )

        true ->
          Upstream.forward(upstream_pid, original_tool_name, args, timeout)
      end

    case result do
      {:ok, result, upstream_meta} ->
        {:ok, result, Map.merge(meta, upstream_meta)}

      {:ok, result} ->
        {:ok, result, enrich_upstream_meta(meta, upstream_pid)}

      {:error, reason, upstream_meta} ->
        Logger.warning("Upstream tool call failed",
          tool: name,
          original_tool: original_tool_name,
          failure: failure_category(reason)
        )

        {:error, "Tool #{name} failed: #{reason}", Map.merge(meta, upstream_meta)}

      {:error, reason} ->
        Logger.warning("Upstream tool call failed",
          tool: name,
          original_tool: original_tool_name,
          failure: failure_category(reason)
        )

        {:error, "Tool #{name} failed: #{reason}", enrich_upstream_meta(meta, upstream_pid)}
    end
  end

  defp effective_upstream_deadline_ms(timeout, opts) do
    case Keyword.get(opts, :deadline_ms) do
      deadline_ms when is_integer(deadline_ms) and is_integer(timeout) and timeout > 0 ->
        min(deadline_ms, System.monotonic_time(:millisecond) + timeout)

      deadline_ms when is_integer(deadline_ms) ->
        deadline_ms

      _missing ->
        nil
    end
  end

  defp maybe_put_deadline_ms(map, deadline_ms) when is_integer(deadline_ms),
    do: Map.put(map, :deadline_ms, deadline_ms)

  defp maybe_put_deadline_ms(map, _deadline_ms), do: map

  defp base_meta(execution_kind, name, timeout, extra \\ []) do
    {namespace, _} =
      case String.split(name, "::", parts: 2) do
        [ns, _rest] -> {ns, name}
        _other -> {name, name}
      end

    [
      execution_kind: execution_kind,
      tool_namespace: namespace,
      timeout_ms: timeout
    ]
    |> Keyword.merge(extra)
    |> Enum.into(%{})
  end

  defp enrich_upstream_meta(meta, upstream_pid) do
    case safe_upstream_status(upstream_pid) do
      %{name: name, prefix: prefix, transport: transport, negotiated_version: version} ->
        Map.merge(meta, %{
          upstream_name: name,
          upstream_prefix: prefix,
          upstream_transport: transport,
          upstream_protocol_version: version,
          attempt_count: 1
        })

      _ ->
        Map.put(meta, :attempt_count, 1)
    end
  end

  defp safe_upstream_status(upstream_pid) do
    Upstream.status(upstream_pid)
  rescue
    _exception -> nil
  catch
    :exit, _reason -> nil
  end

  defp upstream_prefix(namespaced_name) do
    case String.split(namespaced_name, "::", parts: 2) do
      [prefix, _name] -> prefix
      _other -> namespaced_name
    end
  end

  defp upstream_cache_ttl(tool_name) do
    prefix = upstream_prefix(tool_name)
    upstreams = Application.get_env(:backplane, :upstreams, [])

    case Enum.find(upstreams, fn upstream ->
           upstream[:prefix] == prefix or upstream["prefix"] == prefix
         end) do
      nil ->
        nil

      upstream ->
        cache_ttl = upstream[:cache_ttl] || upstream["cache_ttl"]
        cache_tools = upstream[:cache_tools] || upstream["cache_tools"]

        cond do
          is_nil(cache_ttl) -> nil
          is_nil(cache_tools) -> parse_ttl(cache_ttl)
          tool_name in cache_tools -> parse_ttl(cache_ttl)
          true -> nil
        end
    end
  end

  defp parse_ttl(ttl) when is_integer(ttl), do: ttl

  defp parse_ttl(ttl) when is_binary(ttl) do
    case Backplane.Utils.parse_interval(ttl) do
      {:ok, seconds} -> seconds * 1_000
      :error -> nil
    end
  end

  defp parse_ttl(_ttl), do: nil

  defp observability_with_client(%{observability: observability, client: client})
       when is_map(observability) do
    Map.put(observability, :client, client)
  end

  defp observability_with_client(_context), do: nil

  defp list_prompts(auth) do
    PromptRegistry.list()
    |> Enum.filter(&managed_prompt_authorized?(&1, auth))
    |> Enum.map(&json_keys(&1.descriptor))
    |> Enum.sort_by(& &1["name"])
  end

  defp get_prompt(%{"name" => name} = params, auth) when is_binary(name) and name != "" do
    case PromptRegistry.lookup(name) do
      nil -> {:error, :not_found, "Prompt not found: not found"}
      entry -> get_managed_prompt(entry, params["arguments"] || %{}, auth)
    end
  end

  defp get_prompt(_params, _auth),
    do: {:error, :invalid_params, "Invalid params: 'name' is required"}

  defp endpoint_auth?(%{resource: resource}), do: Resources.endpoint?(resource)
  defp endpoint_auth?(_auth), do: false

  defp get_managed_prompt(entry, arguments, auth) when is_map(arguments) do
    if managed_prompt_authorized?(entry, auth) do
      case invoke_managed_prompt(entry, arguments, auth) do
        {:ok, prompt} ->
          {:ok, json_keys(prompt)}

        {:error, :invalid_arguments} ->
          {:error, :invalid_params, "Invalid params"}

        {:error, reason} when reason in [:not_found, :unauthorized] ->
          {:error, :not_found, "Prompt not found: not found"}

        {:error, _reason} ->
          log_managed_prompt_failure(entry)
          internal_error()

        :internal_error ->
          log_managed_prompt_failure(entry)
          internal_error()
      end
    else
      {:error, :not_found, "Prompt not found: not found"}
    end
  end

  defp get_managed_prompt(_entry, _arguments, _auth),
    do: {:error, :invalid_params, "Invalid params: 'arguments' must be an object"}

  defp invoke_managed_prompt(entry, arguments, auth) do
    entry.service.get_prompt(entry.name, arguments, auth)
  rescue
    _exception -> :internal_error
  catch
    _kind, _reason -> :internal_error
  end

  defp log_managed_prompt_failure(entry) do
    Logger.warning("Managed prompt failed",
      prompt_name: entry.name,
      prompt_service: inspect(entry.service)
    )
  end

  defp managed_prompt_authorized?(entry, %{kind: kind, client_id: client_id, scopes: scopes})
       when kind in [:oauth, :client_token] and is_binary(client_id) and client_id != "" and
              is_list(scopes) do
    entry.permission in scopes or "*" in scopes or "#{entry.prefix}::*" in scopes or
      entry.scope_target in scopes
  end

  defp managed_prompt_authorized?(_entry, %{kind: kind}) when kind in [:open, :legacy],
    do: true

  defp managed_prompt_authorized?(_entry, _auth), do: false

  # The global tool list must not leak through a named endpoint.
  defp compute_completions(ref, argument, context) do
    if endpoint_auth?(context.auth), do: [], else: root_completions(ref, argument, context)
  end

  defp root_completions(
         %{"type" => "ref/tool", "name" => _},
         %{"name" => "tool_name"} = argument,
         context
       ) do
    advertised_tools(context)
    |> Enum.map(& &1.name)
    |> filter_by_prefix(argument["value"] || "")
  rescue
    _exception -> []
  end

  defp root_completions(
         %{"type" => "ref/prompt", "name" => prompt_name},
         %{"name" => _} = argument,
         _context
       ),
       do: complete_prompt_argument(prompt_name, argument["value"] || "")

  defp root_completions(_, _, _), do: []
  defp complete_prompt_argument(_prompt_name, _prefix), do: []
  defp filter_by_prefix(values, ""), do: Enum.take(values, 20)

  defp filter_by_prefix(values, prefix) do
    values
    |> Enum.filter(&String.starts_with?(&1, prefix))
    |> Enum.take(20)
  end

  defp management_tool?(name) when is_binary(name) do
    String.starts_with?(name, "admin::") or String.starts_with?(name, "hub::")
  end

  defp tool_to_json(tool, version) do
    base = %{
      "name" => tool.name,
      "description" => tool.description,
      "inputSchema" => json_keys(tool.input_schema)
    }

    base =
      if supports_since?(version, "2025-03-26") and tool.annotations,
        do: Map.put(base, "annotations", json_keys(tool.annotations)),
        else: base

    base =
      if supports_since?(version, "2025-06-18") and tool.output_schema,
        do: Map.put(base, "outputSchema", json_keys(tool.output_schema)),
        else: base

    base =
      if Protocol.legacy?(version) and Info.version_gte?(version, "2025-11-25") and tool.icon,
        do: Map.put(base, "icon", json_keys(tool.icon)),
        else: base

    if Protocol.modern?(version) do
      base
      |> then(&if tool.title, do: Map.put(&1, "title", tool.title), else: &1)
      |> then(&if tool.icons, do: Map.put(&1, "icons", json_keys(tool.icons)), else: &1)
      |> then(&if tool.meta, do: Map.put(&1, "_meta", json_keys(tool.meta)), else: &1)
    else
      base
    end
  end

  defp supports_since?(version, threshold) do
    Protocol.modern?(version) or Info.version_gte?(version, threshold)
  end

  defp build_tool_call_result(result_name, result) do
    content = if is_map(result), do: result["content"] || result[:content]

    if is_list(content) do
      base = %{"content" => json_keys(content)}

      base =
        case fetch_key(result, "structuredContent", :structuredContent) do
          {:ok, structured_content} ->
            Map.put(base, "structuredContent", json_keys(structured_content))

          :error ->
            base
        end

      case fetch_key(result, "isError", :isError) do
        {:ok, true} -> Map.put(base, "isError", true)
        _other -> base
      end
    else
      tool = ToolRegistry.lookup(result_name)
      base = %{"content" => [%{"type" => "text", "text" => format_result(result)}]}

      if tool && tool.output_schema && is_map(result),
        do: Map.put(base, "structuredContent", json_keys(result)),
        else: base
    end
  end

  defp fetch_key(map, string_key, atom_key) do
    case Map.fetch(map, string_key) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(map, atom_key)
    end
  end

  defp format_result(result) when is_binary(result), do: result

  defp format_result(result) do
    Formata.JSON.encode!(result)
  rescue
    _error in [ArgumentError, Elixir.Protocol.UndefinedError] -> inspect(result)
  end

  defp format_error(message) when is_binary(message), do: message
  defp format_error(message), do: inspect(message)

  defp json_keys(value) when is_list(value), do: Enum.map(value, &json_keys/1)

  defp json_keys(value) when is_map(value) and not is_struct(value) do
    Map.new(value, fn {key, nested} -> {to_string(key), json_keys(nested)} end)
  end

  defp json_keys(value), do: value

  defp internal_error, do: {:error, :internal_error, "Internal error"}
  defp failure_category(%module{}), do: inspect(module)
  defp failure_category(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp failure_category(_reason), do: "runtime_failure"
end
