defmodule Backplane.Memory.LLM.ChatClient do
  @moduledoc "Streamed Responses and Messages requests for Memory distillation."

  alias Backplane.AiProtocol.{Codec, Request}
  alias Backplane.LLM.MemoryStream
  alias Backplane.Memory.Config
  alias Backplane.Memory.LLM.{Client, Stream}

  @body_preview_chars 300

  @type tool_call :: %{id: String.t(), name: String.t(), arguments: map()}
  @type result :: %{content: String.t() | nil, tool_calls: [tool_call()], usage: map() | nil}

  @spec complete([map()], [map()], keyword()) :: {:ok, result()} | {:error, String.t()}
  def complete(messages, tools, opts \\ []) when is_list(messages) and is_list(tools) do
    case model(opts) do
      nil -> {:error, "memory.llm_model not configured"}
      model -> do_complete(messages, tools, model, opts)
    end
  end

  @doc "Probe streamed tool calling using only synthetic input. Never execute the returned call."
  def check_tools(model, opts \\ []) when is_binary(model) do
    messages = [
      %{
        role: :user,
        content: [%{type: :text, text: "Call memory_probe once with ok set to true."}]
      }
    ]

    tools = [
      %{
        name: "memory_probe",
        description: "Confirm tool calling for this synthetic test.",
        parameters: %{
          "type" => "object",
          "properties" => %{"ok" => %{"type" => "boolean"}},
          "required" => ["ok"],
          "additionalProperties" => false
        }
      }
    ]

    case complete(messages, tools, Keyword.put(opts, :model, model)) do
      {:ok, %{tool_calls: [%{name: "memory_probe", arguments: %{"ok" => true}}]}} -> :ok
      {:ok, _} -> {:error, :missing_tool_call}
      {:error, _} -> {:error, :request_failed}
    end
  end

  defp model(opts) do
    case Keyword.get(opts, :model) || Config.llm_model() do
      model when is_binary(model) -> if String.trim(model) == "", do: nil, else: model
      _ -> nil
    end
  end

  defp do_complete(messages, tools, model, opts) do
    {operation, codec, input, settings} = protocol(Config.llm_api(), messages)

    with {:ok, request} <-
           Request.new(%{
             model: model,
             input: input,
             tools: Enum.map(tools, &tool/1),
             settings: settings
           }),
         {:ok, body} <- Codec.encode_request(codec, request, stream: true),
         {:ok, result} <- Stream.run(codec, &Client.stream(operation, options(body, opts), &1)) do
      {:ok, result}
    else
      {:error, reason} -> {:error, failure(reason, model)}
    end
  end

  defp protocol("responses", messages) do
    {system, input} = Enum.split_with(messages, &(&1.role == :system))
    instructions = for message <- system, block <- message.content, do: block.text

    {:responses, :openai_responses, input,
     %{"store" => false, "instructions" => Enum.join(instructions, "\n")}}
  end

  defp protocol("messages", messages),
    do: {:messages, :anthropic, messages, %{"max_tokens" => 8192}}

  defp tool(tool) do
    %{
      name: tool.name,
      description: Map.get(tool, :description, ""),
      input_schema: Map.get(tool, :parameters, %{"type" => "object"})
    }
  end

  defp options(body, opts) do
    [
      headers: [
        {"accept", "text/event-stream"},
        {"accept-encoding", "identity"},
        {"x-backplane-memory-origin", "agent"},
        {"x-backplane-memory-capture", "skip"}
      ],
      json: body,
      receive_timeout: MemoryStream.connection_timeout(),
      retry: false
    ] ++ Keyword.get(opts, :http_options, [])
  end

  defp failure(:first_token_timeout, model),
    do: "Timed out waiting 600 seconds for the first token from #{model}"

  defp failure(:connection_timeout, model),
    do: "Connection to #{model} exceeded the one-hour limit"

  defp failure(:max_output_tokens, model),
    do: "Model #{model} reached its output token limit before finishing"

  defp failure(:refusal, model), do: "Model #{model} refused the request"

  defp failure({:http, status, body}, model),
    do: "LLM proxy returned HTTP #{status} for model #{model}: #{preview(body)}"

  defp failure(%Backplane.HTTPClient.Error{} = error, _model),
    do: "LLM proxy unreachable: #{reason_text(error)}"

  defp failure(%Backplane.AiProtocol.Error{message: message}, model),
    do: "LLM protocol error for model #{model}: #{message}"

  defp failure(reason, model), do: "LLM stream for model #{model} ended: #{reason}"

  defp preview(body) when is_binary(body), do: String.slice(body, 0, @body_preview_chars)

  defp preview(body) do
    body |> Formata.JSON.encode!() |> preview()
  rescue
    _error in [ArgumentError, Protocol.UndefinedError, ErlangError] -> preview(inspect(body))
  end

  # Keep transport failures readable ("connection refused"), not an inspected atom.
  defp reason_text(%Backplane.HTTPClient.Error{reason: reason}) when is_atom(reason) do
    case :inet.format_error(reason) do
      ~c"unknown POSIX error" -> inspect(reason)
      message -> List.to_string(message)
    end
  end

  defp reason_text(exception), do: Exception.message(exception)
end
