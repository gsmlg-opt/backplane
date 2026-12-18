defmodule Backplane.Memory.LLM.Stream do
  @moduledoc """
  Decode one streamed generation. Only generated content ends the first-token
  wait. Both deadlines start at submission and neither is renewed by traffic.
  No tool is released to the agent before the protocol's complete terminal.
  """

  alias Backplane.AiProtocol.Codec
  alias Backplane.LLM.MemoryStream

  def run(
        protocol,
        request,
        first_ms \\ MemoryStream.first_token_timeout(),
        total_ms \\ MemoryStream.connection_timeout()
      ) do
    owner = self()
    tag = make_ref()
    started = now()
    # Linking also stops the upstream when the runtime cancels this provider.
    task = Task.async(fn -> request.(fn chunk -> send(owner, {tag, chunk}) end) end)

    state = %{
      protocol: protocol,
      decoder: Codec.stream_new(protocol),
      first: started + first_ms,
      deadline: started + total_ms,
      text: [],
      calls: [],
      usage: nil,
      terminal: :incomplete
    }

    try do
      await(task, tag, state)
    after
      Task.shutdown(task, :brutal_kill)
    end
  end

  defp await(%Task{ref: ref} = task, tag, state) do
    remaining = min(state.first || state.deadline, state.deadline) - now()

    if remaining <= 0 do
      timeout(state)
    else
      receive do
        {^tag, bytes} ->
          with {:ok, next} <-
                 consume(state, Codec.stream_feed(state.protocol, state.decoder, bytes)) do
            await(task, tag, next)
          end

        {^ref, {:ok, %{status: 200}}} ->
          with {:ok, result} <-
                 consume(state, Codec.stream_finish(state.protocol, state.decoder, :eof)) do
            finish(result)
          end

        {^ref, {:ok, response}} ->
          {:error, {:http, response.status, response.body}}

        {^ref, {:error, reason}} ->
          {:error, reason}

        {:DOWN, ^ref, :process, _, _} ->
          {:error, :closed}
      after
        remaining -> timeout(state)
      end
    end
  end

  defp timeout(%{first: first, deadline: deadline}) when is_integer(first) and first < deadline,
    do: {:error, :first_token_timeout}

  defp timeout(_), do: {:error, :connection_timeout}
  defp now, do: System.monotonic_time(:millisecond)

  defp consume(_state, {:error, error, _decoder}), do: {:error, error}

  defp consume(state, {:ok, decoder, events}) do
    {:ok, Enum.reduce(events, %{state | decoder: decoder}, &event/2)}
  end

  defp event(%{type: :text_delta, text: text}, state) when is_binary(text) and text != "",
    do: %{state | first: nil, text: [text | state.text]}

  defp event(%{type: :reasoning_delta, text: text}, state) when is_binary(text) and text != "",
    do: %{state | first: nil}

  defp event(%{type: type}, state) when type in [:tool_call_start, :tool_call_delta],
    do: %{state | first: nil}

  defp event(%{type: :tool_call_done} = event, state) do
    call = %{id: event.call_id, name: event.name, arguments: arguments(event.content)}
    %{state | first: nil, calls: [call | state.calls]}
  end

  defp event(%{type: :usage, usage: usage}, state) do
    counts = %{
      input_tokens: usage.input_tokens,
      output_tokens: usage.output_tokens,
      cached_tokens: usage.cache_read_tokens,
      reasoning_tokens: usage.reasoning_tokens
    }

    %{state | usage: Map.merge(state.usage || %{}, counts, fn _, old, new -> new || old end)}
  end

  defp event(%{type: :terminal, completeness: :complete, stop_reason: reason}, state)
       when reason in [:stop, :tool_use],
       do: %{state | terminal: :complete}

  defp event(%{type: :terminal, stop_reason: reason}, state),
    do: %{state | terminal: reason || :incomplete}

  defp event(_, state), do: state

  # The Responses codec has already validated the JSON object at tool completion.
  defp arguments(%{tool_call: %{raw_arguments: {:json, json}}}), do: Formata.JSON.decode!(json)

  defp arguments(args) when is_map(args), do: args

  defp finish(%{terminal: :complete} = state) do
    content = if state.text != [], do: state.text |> Enum.reverse() |> IO.iodata_to_binary()
    {:ok, %{content: content, tool_calls: Enum.reverse(state.calls), usage: state.usage}}
  end

  defp finish(state), do: {:error, state.terminal}
end
