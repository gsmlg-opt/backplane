defmodule Backplane.Memory.LLM.Client do
  @moduledoc "Runs Memory requests through the in-process LLM router."

  def post(operation, options) do
    if Keyword.has_key?(options, :adapter) do
      path = if operation == :chat, do: "/v1/chat/completions", else: "/v1/embeddings"
      Backplane.HTTPClient.post(Keyword.put(options, :url, "http://localhost" <> path))
    else
      internal_request(operation, options)
    end
  end

  # Keep response messages isolated from the calling agent and bound the whole request.
  defp internal_request(operation, options) do
    task =
      Task.Supervisor.async_nolink(Backplane.Memory.Distill.TaskSupervisor, fn ->
        Backplane.LLM.Router.memory_request(operation, options[:json], options[:headers])
      end)

    case Task.yield(task, options[:receive_timeout]) || Task.shutdown(task, :brutal_kill) do
      {:ok, response} -> {:ok, response}
      {:exit, _} -> {:error, %Backplane.HTTPClient.Error{reason: :closed}}
      nil -> {:error, %Backplane.HTTPClient.Error{reason: :timeout}}
    end
  end
end
