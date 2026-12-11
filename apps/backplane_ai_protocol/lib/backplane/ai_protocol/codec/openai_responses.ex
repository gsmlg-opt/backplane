defmodule Backplane.AiProtocol.Codec.OpenAIResponses do
  @moduledoc """
  Pure Responses codec for text, JSON function and raw custom tools, including
  ordered text, image and encrypted tool outputs. See
  `Backplane.AiProtocol.ContentBlock` for the canonical data forms.

  Tool result status `nil` or `:success` encodes as an ordinary completed output.
  Status `:error` is incompatible: Responses has no semantic `is_error` field,
  and a function item's lifecycle status cannot represent a tool error.

  Ordinary functions with optional object properties use `strict: false`, including
  nested schema objects. Explicit function strictness takes precedence. Custom
  declarations retain their raw input format.

  Canonical `namespace::name` identities use native namespace declarations and call fields.
  Unsupported content and unresolved state fail before transport. This codec does not execute
  tools or grant authority. Hosts own dispatch and capability selection.
  """
  @behaviour Backplane.AiProtocol.Codec

  alias Backplane.AiProtocol.{
    ContentBlock,
    Error,
    HostedSearch,
    Request,
    Response,
    Serialization,
    StreamEvent,
    ToolCall,
    Usage,
    Validation
  }

  alias Backplane.AiProtocol.Codec.Common
  alias Backplane.AiProtocol.Codec.OpenAIResponses.CodexTools

  @doc """
  Prepares request-scoped codec options for the Codex Responses backend.
  Pass the returned options to encoding and to buffered or streaming decoding
  for this request. Message-board calls keep their canonical host identities.
  With `:history_notes` set to `:local`, host-owned History and Notes functions
  use the `local_history` and `local_notes` wire namespaces and their original
  plaintext schemas. With `:remote_encrypted` (the default), they use the Codex
  namespaces and wire schemas. The host supplies the encrypted schema fields
  and selects the backend before preparing the request.

  Hosts that build their own wire body can use `wire_tool_name/2` and
  `wire_tool_parameters/3` with the same options.
  """
  @spec codex_tool_options(Request.t(), keyword()) :: {:ok, keyword()} | {:error, Error.t()}
  def codex_tool_options(%Request{} = request, opts \\ []) do
    opts = Keyword.put_new(opts, :history_notes, :remote_encrypted)

    with {:ok, projection} <- CodexTools.new(request, opts[:history_notes]) do
      {:ok, Keyword.put(opts, :codex_tool_projection, projection)}
    end
  end

  @doc "Returns the qualified wire name for a declaration or a replayed tool call."
  @spec wire_tool_name(String.t(), keyword()) :: String.t()
  def wire_tool_name(name, opts),
    do: CodexTools.wire_name(name, opts[:codex_tool_projection])

  @doc "Projects function parameters without changing the canonical tool's validation schema."
  @spec wire_tool_parameters(String.t(), map() | nil, keyword()) :: map() | nil
  def wire_tool_parameters(name, schema, opts),
    do: CodexTools.parameters(name, schema, opts[:codex_tool_projection])

  @impl true
  def encode_request(%Request{model: model} = request, opts) when is_binary(model) do
    with :ok <- CodexTools.validate_request(request, opts[:codex_tool_projection]),
         :ok <- Backplane.AiProtocol.Media.preflight(request, :openai_responses, opts),
         :ok <- Common.reject_state_references(request),
         :ok <-
           Common.reject_reserved(
             request.settings,
             request.output_constraints,
             ~w(model input tools stream)
           ),
         {:ok, input} <- encode_input(request, opts),
         {:ok, tools} <- encode_tools(request.tools, opts),
         {:ok, hosted_tools} <- HostedSearch.declarations(request, :openai_responses, opts),
         tools = tools ++ hosted_tools do
      wire = %{"model" => model, "input" => input, "stream" => Keyword.get(opts, :stream, false)}
      wire = if tools == [], do: wire, else: Map.put(wire, "tools", tools)

      with {:ok, settings} <- portable(request.settings || %{}),
           {:ok, constraints} <- portable(request.output_constraints || %{}) do
        {:ok, wire |> Map.merge(settings) |> Map.merge(constraints)}
      end
    end
  end

  def encode_request(_request, _opts), do: invalid("Responses model must be a concrete string")

  defp encode_input(request, opts) do
    calls =
      for %{content: blocks} <- request.input,
          %{type: :tool_call, tool_call: call} <- blocks,
          do: call

    with :ok <- unique_ids(calls), do: encode_messages(request.input, %{}, [], opts)
  end

  defp encode_messages([], _kinds, acc, _opts), do: {:ok, acc |> Enum.reverse() |> List.flatten()}

  defp encode_messages([message | rest], kinds, acc, opts) do
    with {:ok, items} <- encode_message(message, kinds, opts) do
      encode_messages(rest, record_call_kinds(message, kinds), [items | acc], opts)
    end
  end

  defp record_call_kinds(%{role: :assistant, content: blocks}, kinds) do
    Enum.reduce(blocks, kinds, fn
      %{type: :tool_call, tool_call: call}, kinds ->
        Map.put(kinds, call.id, argument_kind(call.raw_arguments))

      _, kinds ->
        kinds
    end)
  end

  defp record_call_kinds(_message, kinds), do: kinds

  defp encode_message(%{role: :tool} = message, kinds, opts) do
    with :ok <- tool_result_status(message.status),
         {:ok, kind} <- fetch_kind(kinds, message.tool_call_id),
         {:ok, output} <- encode_tool_output(message, opts) do
      type = if kind == :custom, do: "custom_tool_call_output", else: "function_call_output"
      {:ok, [%{"type" => type, "call_id" => message.tool_call_id, "output" => output}]}
    end
  end

  defp encode_message(%{role: :user, content: blocks}, _kinds, _opts) do
    with {:ok, content} <- collect(blocks, &encode_user_content/1) do
      if Enum.any?(content, &(&1["type"] == "input_image")) do
        {:ok, [%{"type" => "message", "role" => "user", "content" => content}]}
      else
        {:ok, Enum.map(content, &%{"type" => "message", "role" => "user", "content" => [&1]})}
      end
    end
  end

  defp encode_message(%{role: role, content: blocks}, _kinds, opts) do
    collect(blocks, fn
      %ContentBlock{type: type} = block when type in [:text, :hosted_search] ->
        type = if role == :assistant, do: "output_text", else: "input_text"

        with {:ok, text} <- HostedSearch.projected_text(block, opts),
             do:
               {:ok,
                %{
                  "type" => "message",
                  "role" => to_string(role),
                  "content" => [%{"type" => type, "text" => text}]
                }}

      %ContentBlock{type: :tool_call, tool_call: call} when role == :assistant ->
        encode_call(call, opts)

      _ ->
        Common.unsupported("responses_content")
    end)
  end

  defp encode_message(_state, _kinds, _opts), do: Common.unsupported("provider_state")

  defp encode_user_content(%ContentBlock{type: :text, text: text}),
    do: {:ok, %{"type" => "input_text", "text" => text}}

  defp encode_user_content(
         %ContentBlock{type: :image, extensions: extensions, reason: nil} = block
       )
       when extensions == %{},
       do: encode_input_image(block.data)

  defp encode_user_content(_block), do: Common.unsupported("responses_content")

  defp tool_result_status(status) when status in [nil, :success], do: :ok
  defp tool_result_status(_status), do: Common.unsupported("responses_tool_error_status")

  defp encode_tool_output(message, opts) do
    if Enum.any?(message.content, &(&1.type in [:image, :encrypted_content])) do
      if message.extensions == %{},
        do: collect(message.content, &encode_tool_output_block(&1, opts)),
        else: Common.unsupported("responses_tool_message_metadata")
    else
      Common.tool_result_text(message.content)
    end
  end

  defp encode_tool_output_block(%ContentBlock{extensions: extensions, reason: reason}, _opts)
       when extensions != %{} or not is_nil(reason),
       do: Common.unsupported("responses_tool_content_metadata")

  defp encode_tool_output_block(%ContentBlock{type: :text, text: text}, _opts),
    do: {:ok, %{"type" => "input_text", "text" => text}}

  defp encode_tool_output_block(%ContentBlock{type: :encrypted_content} = block, opts) do
    with {:ok, %ContentBlock{data: %{"encrypted_content" => ciphertext}}} <-
           ContentBlock.new(block, opts) do
      {:ok, %{"type" => "encrypted_content", "encrypted_content" => ciphertext}}
    end
  end

  defp encode_tool_output_block(%ContentBlock{type: :image, data: data}, _opts),
    do: encode_input_image(data)

  defp encode_tool_output_block(_block, _opts), do: Common.unsupported("responses_tool_content")

  defp encode_input_image(data) when is_map(data) do
    with true <- Enum.all?(Map.keys(data), &(&1 in ~w(data mime_type detail))),
         mime when mime in ~w(image/png image/jpeg image/webp image/gif) <- data["mime_type"],
         detail when detail in ~w(auto low high original) <- Map.get(data, "detail", "auto"),
         {:ok, uri} <- image_uri(data["data"], mime) do
      {:ok, %{"type" => "input_image", "image_url" => uri, "detail" => detail}}
    else
      _ -> Common.unsupported("responses_image_form")
    end
  end

  defp encode_input_image(_data), do: Common.unsupported("responses_image_form")

  defp image_uri(data, mime) when is_binary(data) do
    prefix = "data:#{mime};base64,"

    {payload, uri} =
      if String.starts_with?(data, prefix),
        do: {binary_part(data, byte_size(prefix), byte_size(data) - byte_size(prefix)), data},
        else: {data, prefix <> data}

    case Base.decode64(payload) do
      {:ok, bytes} when byte_size(bytes) > 0 -> {:ok, uri}
      _ -> Common.unsupported("responses_image_data")
    end
  end

  defp image_uri(_data, _mime), do: Common.unsupported("responses_image_data")

  defp fetch_kind(kinds, id) do
    case Map.fetch(kinds, id) do
      {:ok, kind} -> {:ok, kind}
      :error -> invalid("Responses tool result requires a preceding typed tool call")
    end
  end

  defp encode_call(call, opts) do
    identity = native_identity(call.name, opts) |> Map.put("call_id", call.id)

    case call.raw_arguments do
      {:custom, input} ->
        {:ok, Map.merge(identity, %{"type" => "custom_tool_call", "input" => input})}

      arguments ->
        with {:ok, object} <- Common.json_arguments(arguments) do
          json = Formata.JSON.encode!(object)
          {:ok, Map.merge(identity, %{"type" => "function_call", "arguments" => json})}
        end
    end
  rescue
    _error in [ArgumentError, Protocol.UndefinedError] ->
      invalid("Responses tool arguments cannot be encoded as JSON")
  end

  defp encode_tools(tools, opts) do
    collect(tools || [], fn tool ->
      identity = native_identity(tool.name, opts)

      declaration = %{
        "name" => identity["name"],
        "type" => if(tool.input_kind == :custom, do: "custom", else: "function")
      }

      declaration =
        if tool.description,
          do: Map.put(declaration, "description", tool.description),
          else: declaration

      value =
        if tool.input_kind == :custom,
          do: tool.format,
          else: wire_tool_parameters(tool.name, tool.input_schema || %{"type" => "object"}, opts)

      key = if tool.input_kind == :custom, do: "format", else: "parameters"

      with {:ok, value} <- portable(value) do
        strict = function_strict(tool, value, opts)

        declaration =
          if is_boolean(strict), do: Map.put(declaration, "strict", strict), else: declaration

        declaration = if value, do: Map.put(declaration, key, value), else: declaration
        {:ok, {identity["namespace"], declaration}}
      end
    end)
    |> case do
      {:ok, declarations} ->
        {tools, _seen} =
          Enum.reduce(declarations, {[], MapSet.new()}, fn
            {nil, tool}, {acc, seen} ->
              {acc ++ [tool], seen}

            {namespace, _}, {acc, seen} ->
              if MapSet.member?(seen, namespace) do
                {acc, seen}
              else
                nested = for {^namespace, tool} <- declarations, do: tool

                {acc ++ [encode_namespace(namespace, nested, opts)], MapSet.put(seen, namespace)}
              end
          end)

        {:ok, tools}

      error ->
        error
    end
  end

  defp function_strict(%{input_kind: :custom}, _schema, _opts), do: nil

  defp function_strict(%{strict: strict}, _schema, _opts) when is_boolean(strict), do: strict

  defp function_strict(tool, schema, opts) do
    if CodexTools.archive?(tool.name, opts[:codex_tool_projection]) or
         optional_properties?(schema),
       do: false
  end

  @schema_maps ~w(properties patternProperties $defs definitions dependentSchemas dependencies)
  @subschemas ~w(items prefixItems additionalItems contains unevaluatedItems additionalProperties
                 unevaluatedProperties propertyNames allOf anyOf oneOf not if then else contentSchema)

  defp optional_properties?(schema) when is_map(schema) do
    optional_object_properties?(schema["properties"], Map.get(schema, "required", [])) or
      Enum.any?(schema, fn
        {key, definitions} when key in @schema_maps and is_map(definitions) ->
          Enum.any?(definitions, fn {_name, definition} -> optional_properties?(definition) end)

        {key, subschema} when key in @subschemas ->
          optional_properties?(subschema)

        _ ->
          false
      end)
  end

  defp optional_properties?(schemas) when is_list(schemas),
    do: Enum.any?(schemas, &optional_properties?/1)

  defp optional_properties?(_value), do: false

  defp optional_object_properties?(properties, required)
       when is_map(properties) and is_list(required),
       do: Enum.any?(Map.keys(properties), &(&1 not in required))

  defp optional_object_properties?(_properties, _required), do: false

  defp encode_namespace(namespace, tools, opts) do
    declaration = %{"type" => "namespace", "name" => namespace, "tools" => tools}

    if opts[:codex_tool_projection],
      do: Map.put(declaration, "description", "Tools in the #{namespace} namespace."),
      else: declaration
  end

  @impl true
  def decode_response(status, _headers, body, opts) when status in 200..299 do
    with {:ok, document} <- Common.decode_json(body),
         :ok <- Validation.term(document, Keyword.get(opts, :limits, %{})),
         true <- document["status"] in ["completed", "incomplete"],
         {:ok, output} <- decode_output(document["output"], opts),
         :ok <- validate_output_status(document["status"], output),
         :ok <- unique_ids(for %{tool_call: call} <- output, call != nil, do: call),
         :ok <- unique_search_ids(output),
         {:ok, usage} <- usage(document["usage"]),
         {:ok, response} <-
           Response.new(%{
             output: output,
             stop_reason: stop_reason(document, output),
             completeness: if(document["status"] == "completed", do: :complete, else: :partial),
             usage: usage,
             resolved_model: document["model"]
           }) do
      {:ok, response}
    else
      false -> invalid("Responses document is missing a supported terminal status")
      error -> error
    end
  end

  def decode_response(status, headers, body, opts), do: decode_error(status, headers, body, opts)

  @impl true
  def decode_error(status, headers, body, opts),
    do: Backplane.AiProtocol.Codec.OpenAI.decode_error(status, headers, body, opts)

  defp decode_output(output, opts) when is_list(output) do
    collect(output, fn
      %{"type" => type} = item when type in ["function_call", "custom_tool_call"] ->
        with {:ok, call} <- decode_call(item, opts),
             do: {:ok, [%ContentBlock{type: :tool_call, tool_call: call}]}

      %{"type" => "web_search_call"} = item ->
        HostedSearch.responses_call(item, opts)

      %{"type" => "message", "content" => content} when is_list(content) ->
        collect(content, fn
          %{"type" => "output_text", "text" => text} = part ->
            HostedSearch.text(text, part["annotations"], "openai_responses", opts)

          %{"type" => "refusal", "refusal" => text} ->
            ContentBlock.new(%{type: :refusal, text: text}, opts)

          _ ->
            Common.unsupported("responses_content")
        end)

      %{"type" => "reasoning"} = item ->
        with {:ok, summary} <- reasoning_blocks(item["summary"], "summary_text", opts),
             {:ok, content} <- reasoning_blocks(item["content"], "reasoning_text", opts) do
          {:ok, summary ++ content}
        end

      _ ->
        Common.unsupported("responses_output")
    end)
    |> case do
      {:ok, blocks} -> {:ok, List.flatten(blocks)}
      error -> error
    end
  end

  defp decode_output(_, _opts), do: invalid("Responses output must be a list")

  defp reasoning_blocks(nil, _type, _opts), do: {:ok, []}

  defp reasoning_blocks(parts, type, opts) when is_list(parts) do
    collect(parts, fn
      %{"type" => ^type, "text" => text} when is_binary(text) ->
        ContentBlock.new(%{type: :reasoning, data: text}, opts)

      _ ->
        Common.unsupported("responses_reasoning_content")
    end)
  end

  defp reasoning_blocks(_parts, _type, _opts), do: invalid("Responses reasoning must be a list")

  defp validate_output_status("completed", _output), do: :ok

  defp validate_output_status("incomplete", output) do
    if Enum.any?(output, &(&1.tool_call != nil)),
      do: invalid("Incomplete Responses document cannot complete tool calls"),
      else: :ok
  end

  defp decode_call(item, opts) do
    with :ok <- completed_item_status(item),
         {:ok, name} <- canonical_identity(item, opts),
         {:ok, raw} <- decode_arguments(item),
         :ok <- bound_input(elem(raw, 1), opts),
         {:ok, call} <-
           ToolCall.new(
             %{id: item["call_id"], native_id: item["id"], name: name, raw_arguments: raw},
             opts
           ),
         do: {:ok, call}
  end

  defp completed_item_status(item) do
    case Map.fetch(item, "status") do
      :error -> :ok
      {:ok, "completed"} -> :ok
      _ -> invalid("Responses tool completion has a non-completed status")
    end
  end

  defp decode_arguments(%{"type" => "custom_tool_call", "input" => input}) when is_binary(input),
    do: {:ok, {:custom, input}}

  defp decode_arguments(%{"type" => "function_call", "arguments" => args}) when is_binary(args) do
    with {:ok, _object} <- Common.json_arguments({:json, args}), do: {:ok, {:json, args}}
  end

  defp decode_arguments(_), do: invalid("Responses tool input has an invalid encoding")

  @impl true
  def stream_new(opts),
    do:
      Common.stream_state(opts)
      |> Map.put(:call_ids, MapSet.new())
      |> Map.put(:hosted_searches, %{})

  @impl true
  def stream_feed(state, bytes), do: Common.feed(state, bytes, &decode_frame/2)
  @impl true
  def stream_finish(state, reason), do: Common.finish(state, reason, &decode_frame/2)

  defp decode_frame(%{terminal?: true} = state, _frame),
    do: {:error, Error.invalid!("Responses event follows terminal"), state}

  defp decode_frame(state, %{data: data}) do
    with {:ok, event} <- Common.decode_json(data),
         :ok <- Validation.term(event, Keyword.get(state.opts, :limits, %{})) do
      model =
        case event do
          %{"response" => %{"model" => model}} -> model
          _ -> nil
        end

      state = Common.observe_model(state, model)
      decode_event(state, event)
    else
      {:error, error} -> {:error, error, state}
    end
  end

  defp decode_event(
         state,
         %{"type" => "response.output_item.added", "item" => %{"type" => type} = item} = event
       )
       when type in ["custom_tool_call", "function_call"] do
    id = item["id"]

    initial =
      if type == "custom_tool_call", do: item["input"] || "", else: item["arguments"] || ""

    with {:ok, name} <- canonical_identity(item, state.opts),
         {:ok, _call} <-
           ToolCall.new(
             %{id: item["call_id"], native_id: id, name: name, raw_arguments: {:custom, initial}},
             state.opts
           ),
         :ok <- bound_input(initial, state.opts),
         :ok <- bound_retained(state, id, initial),
         true <-
           is_binary(id) and id != "" and not Map.has_key?(state.tool_calls, id) and
             not Map.has_key?(state.hosted_searches, id) and
             not MapSet.member?(state.call_ids, item["call_id"]) do
      tool = %{item: item, name: name, input: initial, index: event["output_index"], done?: false}

      next = %{
        state
        | tool_calls: Map.put(state.tool_calls, id, tool),
          call_ids: MapSet.put(state.call_ids, item["call_id"])
      }

      {:ok, next, [stream_event(:tool_call_start, tool)]}
    else
      false -> {:error, Error.invalid!("Responses duplicate or missing tool identity"), state}
      {:error, error} -> {:error, error, state}
    end
  end

  defp decode_event(
         state,
         %{"type" => type, "item" => %{"type" => "web_search_call"} = item} = event
       )
       when type in ["response.output_item.added", "response.output_item.done"] do
    id = item["id"]
    previous = Map.get(state.hosted_searches, id)

    with {:ok, block} <- HostedSearch.responses_call(item, state.opts),
         true <- is_integer(event["output_index"]) and event["output_index"] >= 0,
         true <- is_nil(previous) or previous.index == event["output_index"],
         true <- not Map.has_key?(state.tool_calls, id),
         true <- type != "response.output_item.added" or is_nil(previous),
         true <- type != "response.output_item.done" or not is_nil(previous),
         true <- is_nil(previous) or not previous.done? or previous.block == block,
         true <-
           map_size(state.hosted_searches) < Keyword.get(state.opts, :max_tool_calls, 128) or
             not is_nil(previous) do
      if previous && previous.done? do
        {:ok, state, []}
      else
        entry = %{
          block: block,
          index: event["output_index"],
          done?: type == "response.output_item.done"
        }

        next = put_in(state.hosted_searches[id], entry)

        case bound_searches(next) do
          :ok -> {:ok, next, [HostedSearch.event(block, entry.index)]}
          {:error, error} -> {:error, error, state}
        end
      end
    else
      false ->
        {:error, Error.invalid!("Responses hosted search identity or completion is invalid"),
         state}

      {:error, error} ->
        {:error, error, state}
    end
  end

  defp decode_event(state, %{"type" => type, "item_id" => id} = event)
       when type in ~w(response.web_search_call.in_progress response.web_search_call.searching response.web_search_call.completed) do
    case Map.get(state.hosted_searches, id) do
      %{done?: false} = entry ->
        status = String.replace_prefix(type, "response.web_search_call.", "")
        call = Map.put(entry.block.data["call"], "status", status)

        with true <- event["output_index"] == entry.index,
             {:ok, block} <- HostedSearch.responses_call(call, state.opts),
             next = put_in(state.hosted_searches[id].block, block),
             :ok <- bound_searches(next) do
          {:ok, next, [HostedSearch.event(block, entry.index)]}
        else
          false -> {:error, Error.invalid!("Responses hosted search output index changed"), state}
          {:error, error} -> {:error, error, state}
        end

      _ ->
        {:error, Error.invalid!("Responses hosted search event has no open search"), state}
    end
  end

  defp decode_event(
         state,
         %{"type" => "response.output_text.annotation.added", "annotation" => annotation} = event
       )
       when is_map(annotation) do
    {:ok, state,
     [
       %StreamEvent{
         type: :citation,
         index: event["output_index"],
         content_index: event["content_index"],
         content: %{"source_protocol" => "openai_responses", "citation" => annotation}
       }
     ]}
  end

  defp decode_event(state, %{"type" => type} = event)
       when type in [
              "response.custom_tool_call_input.delta",
              "response.function_call_arguments.delta"
            ] do
    with {:ok, tool} <- fetch_tool(state, event["item_id"]),
         true <- not tool.done? and matches_kind?(tool, type),
         delta when is_binary(delta) <- event["delta"],
         input = tool.input <> delta,
         :ok <- bound_input(input, state.opts),
         :ok <- bound_retained(state, event["item_id"], input) do
      tool = %{tool | input: input}
      next = %{state | tool_calls: Map.put(state.tool_calls, event["item_id"], tool)}
      {:ok, next, [%{stream_event(:tool_call_delta, tool) | arguments_delta: delta}]}
    else
      {:error, error} -> {:error, error, state}
      _ -> {:error, Error.invalid!("Responses invalid tool input delta"), state}
    end
  end

  defp decode_event(state, %{"type" => type} = event)
       when type in [
              "response.custom_tool_call_input.done",
              "response.function_call_arguments.done"
            ] do
    with {:ok, tool} <- fetch_tool(state, event["item_id"]),
         true <- not tool.done? and matches_kind?(tool, type) do
      key = if tool.item["type"] == "custom_tool_call", do: "input", else: "arguments"

      item =
        tool.item
        # The added item's in-progress status does not describe this completion.
        |> Map.delete("status")
        |> Map.merge(Map.take(event, ["status"]))
        |> Map.put(key, event[key])

      complete_tool(state, event["item_id"], item)
    else
      {:error, error} -> {:error, error, state}
      _ -> {:error, Error.invalid!("Responses duplicate or mismatched tool completion"), state}
    end
  end

  defp decode_event(state, %{
         "type" => "response.output_item.done",
         "item" => %{"type" => type} = item
       })
       when type in ["custom_tool_call", "function_call"],
       do: complete_tool(state, item["id"], item)

  defp decode_event(state, %{"type" => "response.output_text.delta", "delta" => text} = event)
       when is_binary(text),
       do:
         {:ok, state,
          [
            %StreamEvent{
              type: :text_delta,
              text: text,
              index: event["output_index"],
              content_index: event["content_index"]
            }
          ]}

  defp decode_event(state, %{"type" => "response.metadata"} = event) do
    if is_map(Map.get(event, "metadata", %{})),
      do: {:ok, state, []},
      else: {:error, Error.invalid!("Responses metadata must be an object"), state}
  end

  defp decode_event(state, %{"type" => type, "delta" => text} = event)
       when type in ~w(response.reasoning_text.delta response.reasoning_summary_text.delta) and
              is_binary(text) do
    {:ok, state,
     [
       %StreamEvent{
         type: :reasoning_delta,
         index: event["output_index"],
         content_index: event["content_index"] || event["summary_index"],
         text: text
       }
     ]}
  end

  defp decode_event(state, %{"type" => type, "text" => text})
       when type in ~w(response.reasoning_text.done response.reasoning_summary_text.done) and
              is_binary(text),
       do: {:ok, state, []}

  defp decode_event(state, %{"type" => type, "response" => response})
       when type in ["response.completed", "response.incomplete"] and is_map(response) do
    with true <- response["status"] == String.replace_prefix(type, "response.", ""),
         {:ok, decoded} <- decode_response(200, [], response, state.opts),
         :ok <- validate_terminal_tools(state, decoded.output),
         :ok <- validate_terminal_searches(state, decoded.output) do
      events = if decoded.usage, do: [%StreamEvent{type: :usage, usage: decoded.usage}], else: []

      {:ok, %{state | terminal?: true},
       events ++
         [
           %StreamEvent{
             type: :terminal,
             stop_reason: decoded.stop_reason,
             completeness: decoded.completeness
           }
         ]}
    else
      false ->
        {:error, Error.invalid!("Responses terminal event has a conflicting status"), state}

      {:error, error} ->
        {:error, error, state}
    end
  end

  defp decode_event(state, %{"type" => type} = event) when type in ["error", "response.failed"] do
    {:error, error} = Common.error(502, event, "OpenAI Responses")
    {:error, error, state}
  end

  defp decode_event(state, %{"type" => type})
       when type in ~w(response.created response.in_progress response.output_item.added response.output_item.done response.content_part.added response.content_part.done response.output_text.done),
       do: {:ok, state, []}

  defp decode_event(state, _),
    do: {:error, Error.invalid!("Unsupported Responses stream event"), state}

  defp bound_searches(state) do
    evidence = Enum.map(state.hosted_searches, fn {_id, entry} -> entry.block.data end)
    Validation.term(evidence, Keyword.get(state.opts, :limits, %{}))
  end

  defp unique_search_ids(output) do
    ids = for %{type: :hosted_search, data: data} <- output, do: data["id"]

    if Enum.uniq(ids) == ids,
      do: :ok,
      else: invalid("Responses hosted search identity is duplicated")
  end

  defp validate_terminal_searches(state, output) do
    searches =
      for %{type: :hosted_search} = block <- output, into: %{}, do: {block.data["id"], block}

    if map_size(searches) == map_size(state.hosted_searches) and
         Enum.all?(state.hosted_searches, fn {id, entry} -> searches[id] == entry.block end),
       do: :ok,
       else: invalid("Responses terminal hosted searches differ from observed evidence")
  end

  defp complete_tool(state, id, item) do
    with {:ok, tool} <- fetch_tool(state, id),
         {:ok, call} <- decode_call(item, state.opts),
         true <-
           call.id == tool.item["call_id"] and call.name == tool.name and
             item["type"] == tool.item["type"],
         input = elem(call.raw_arguments, 1),
         :ok <- bound_retained(state, id, input),
         true <- tool.input == "" or tool.input == input do
      if tool.done? do
        if tool.input == input,
          do: {:ok, state, []},
          else: {:error, Error.invalid!("Responses tool completion changed input"), state}
      else
        tool = %{tool | input: input, done?: true}
        block = %ContentBlock{type: :tool_call, tool_call: call}

        {:ok, %{state | tool_calls: Map.put(state.tool_calls, id, tool)},
         [%{stream_event(:tool_call_done, tool) | content: block}]}
      end
    else
      false ->
        {:error,
         Error.invalid!("Responses tool completion conflicts with accumulated input or identity"),
         state}

      {:error, error} ->
        {:error, error, state}
    end
  end

  defp validate_terminal_tools(state, output) do
    calls = for %{tool_call: call} <- output, call != nil, do: call

    if Enum.all?(state.tool_calls, fn {_id, tool} -> tool.done? end) and
         MapSet.new(calls, & &1.id) == state.call_ids and
         Enum.all?(calls, fn call ->
           Enum.any?(state.tool_calls, fn {_id, tool} ->
             tool.item["call_id"] == call.id and tool.name == call.name and
               tool.input == elem(call.raw_arguments, 1) and
               tool.item["type"] == "custom_tool_call" ==
                 (argument_kind(call.raw_arguments) == :custom)
           end)
         end),
       do: :ok,
       else: invalid("Responses terminal has incomplete or conflicting tool calls")
  end

  defp stream_event(type, tool),
    do: %StreamEvent{
      type: type,
      index: tool.index,
      call_id: tool.item["call_id"],
      native_id: tool.item["id"],
      name: tool.name,
      extensions: %{
        "openai_responses::input_kind" =>
          if(tool.item["type"] == "custom_tool_call", do: "custom", else: "function")
      }
    }

  defp fetch_tool(state, id) do
    case Map.fetch(state.tool_calls, id) do
      {:ok, tool} -> {:ok, tool}
      :error -> invalid("Responses tool event has an unknown item identity")
    end
  end

  defp matches_kind?(tool, type),
    do: tool.item["type"] == "custom_tool_call" == String.contains?(type, "custom_tool_call")

  defp bound_input(input, opts) when is_binary(input) do
    limit = Keyword.get(opts, :max_tool_input_bytes, Validation.default_limits().max_string_bytes)

    if byte_size(input) <= limit,
      do: Validation.term(input, Keyword.get(opts, :limits, %{})),
      else: invalid("Responses tool input exceeds byte limit")
  end

  defp bound_input(_, _opts), do: invalid("Responses tool input must be a string")

  defp bound_retained(state, id, input) do
    count = map_size(state.tool_calls) + if(Map.has_key?(state.tool_calls, id), do: 0, else: 1)

    bytes =
      Enum.reduce(state.tool_calls, byte_size(input), fn
        {^id, _tool}, sum -> sum
        {_id, tool}, sum -> sum + byte_size(tool.input)
      end)

    cond do
      count > Keyword.get(state.opts, :max_tool_calls, 128) ->
        invalid("Responses tool count exceeds limit")

      bytes > Keyword.get(state.opts, :max_total_tool_input_bytes, 1_048_576) ->
        invalid("Responses total tool input exceeds byte limit")

      true ->
        :ok
    end
  end

  defp native_identity(name, opts) do
    case String.split(wire_tool_name(name, opts), "::") do
      [name] -> %{"name" => name}
      [namespace, name] -> %{"namespace" => namespace, "name" => name}
    end
  end

  defp canonical_identity(item, opts) do
    with {:ok, name} <- wire_identity(item),
         do: CodexTools.canonical_name(name, opts[:codex_tool_projection])
  end

  defp wire_identity(%{"name" => name} = item) when is_binary(name) do
    case item["namespace"] do
      nil ->
        if String.contains?(name, "::"),
          do: invalid("Responses native tool name must be unqualified"),
          else: {:ok, name}

      namespace when is_binary(namespace) and namespace != "" ->
        if String.contains?(namespace, "::") or String.contains?(name, "::"),
          do: invalid("Responses native namespace and name must be separate"),
          else: {:ok, namespace <> "::" <> name}

      _ ->
        invalid("Responses tool namespace must be a string")
    end
  end

  defp wire_identity(_), do: invalid("Responses tool name must be a string")

  defp argument_kind({:custom, _}), do: :custom
  defp argument_kind(_), do: :function

  defp unique_ids(calls) do
    if MapSet.size(MapSet.new(calls, & &1.id)) == length(calls),
      do: :ok,
      else: invalid("Duplicate tool call ID")
  end

  defp portable(value) do
    with {:ok, json} <- Serialization.to_json(value), do: Serialization.from_json(json)
  end

  defp usage(nil), do: {:ok, nil}

  defp usage(value) when is_map(value) do
    with {:ok, cached} <- usage_detail(value, "input_tokens_details", "cached_tokens"),
         {:ok, reasoning} <- usage_detail(value, "output_tokens_details", "reasoning_tokens") do
      Usage.new(%{
        mode: :snapshot,
        status:
          if(is_integer(value["input_tokens"]) and is_integer(value["output_tokens"]),
            do: :complete,
            else: :partial
          ),
        source: "openai_responses",
        input_tokens: value["input_tokens"],
        output_tokens: value["output_tokens"],
        native_total: value["total_tokens"],
        cache_read_tokens: cached,
        reasoning_tokens: reasoning
      })
    end
  end

  defp usage(_), do: invalid("Responses usage must be an object")

  defp usage_detail(usage, details_key, counter_key) do
    case Map.get(usage, details_key) do
      nil -> {:ok, nil}
      details when is_map(details) -> {:ok, Map.get(details, counter_key)}
      _ -> invalid("Responses usage #{details_key} must be an object")
    end
  end

  defp stop_reason(%{"status" => "incomplete"}, _output), do: :max_output_tokens

  defp stop_reason(_document, output) do
    cond do
      Enum.any?(output, &(&1.type == :tool_call)) -> :tool_use
      Enum.any?(output, &(&1.type == :refusal)) -> :refusal
      true -> :stop
    end
  end

  defp collect(values, fun) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case fun.(value) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp invalid(message), do: {:error, Error.invalid!(message)}
end
