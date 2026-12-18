defmodule Backplane.Memory.Distill.Provider do
  @moduledoc """
  Agent-runtime provider adapter backed by `Backplane.Memory.LLM.ChatClient`.

  Converts runtime history to portable protocol messages. Tool calls are kept
  in the assistant history for the next Responses or Messages request.

  Context keys: `:chat_client` (module, default `ChatClient`) and `:chat_opts`
  (keyword passed to `complete/3`).
  """

  @behaviour Backplane.AgentRuntime.ConversationAdapter

  alias Backplane.AgentRuntime.Error
  alias Backplane.Memory.LLM.ChatClient

  @impl true
  def stream(request, context) do
    client = Map.get(context, :chat_client, ChatClient)
    opts = Map.get(context, :chat_opts, [])
    messages = Enum.map(Map.get(request, :messages, []), &to_message/1)

    case client.complete(messages, Map.get(request, :tools, []), opts) do
      {:ok, response} -> completed_events(response)
      {:error, error} -> [%{type: :response_started}, %{type: :response_failed, error: error}]
    end
  end

  defp completed_events(%{content: content, tool_calls: calls} = response) do
    usage = Map.get(response, :usage)

    [%{type: :response_started}] ++
      Enum.map(calls, &%{type: :tool_call_completed, tool_call: &1}) ++
      if(usage, do: [%{type: :usage_updated, usage: usage}], else: []) ++
      [
        %{
          type: :response_completed,
          message: %{role: :assistant, content: message_content(content, calls)}
        }
      ]
  end

  defp message_content(content, []), do: content || ""

  defp message_content(content, calls) do
    text = if is_binary(content) and content != "", do: [%{type: :text, text: content}], else: []
    text ++ Enum.map(calls, &Map.put(&1, :type, :tool_call))
  end

  defp to_message(%{role: :tool} = message) do
    %{
      role: :tool,
      tool_call_id: message.tool_call_id,
      content: blocks(tool_result_text(message.result))
    }
  end

  defp to_message(%{role: role, content: content}), do: %{role: role, content: blocks(content)}

  defp blocks(content) when is_binary(content), do: [%{type: :text, text: content}]
  defp blocks(content) when is_list(content), do: Enum.map(content, &block/1)
  defp blocks(_), do: []

  defp block(%{type: :tool_call, tool_call: call}), do: block(Map.put(call, :type, :tool_call))

  defp block(%{type: :tool_call, id: id, name: name} = call) do
    args = Map.get(call, :arguments) || %{}
    raw = if is_binary(args), do: {:json, args}, else: {:structured, args}
    %{type: :tool_call, tool_call: %{id: id, name: name, raw_arguments: raw}}
  end

  defp block(%{type: :text, text: text}), do: %{type: :text, text: text}
  defp block(text) when is_binary(text), do: %{type: :text, text: text}

  defp tool_result_text(%{is_error: true} = result),
    do: encode(%{"error" => error_map(Map.get(result, :error))})

  defp tool_result_text(%{content: content}) when is_binary(content), do: content

  defp tool_result_text(%{content: content}) when is_list(content) do
    if Enum.all?(content, &match?(%{type: :text}, &1)),
      do: Enum.map_join(content, "", & &1.text),
      else: encode(content)
  end

  defp tool_result_text(result), do: encode(result)

  defp error_map(%Error{} = error), do: Error.to_map(error)
  defp error_map(error) when is_binary(error), do: %{"message" => error}
  defp error_map(error), do: %{"message" => inspect(error)}

  defp encode(value) do
    Formata.JSON.encode!(value)
  rescue
    _error in [ArgumentError, Protocol.UndefinedError, ErlangError] -> inspect(value)
  end
end
