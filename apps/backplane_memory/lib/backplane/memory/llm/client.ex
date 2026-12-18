defmodule Backplane.Memory.LLM.Client do
  @moduledoc "Runs Memory requests through the in-process LLM router."

  def stream(operation, options, on_chunk) when operation in [:responses, :messages] do
    if Keyword.has_key?(options, :adapter) do
      with {:ok, %{status: 200, body: body} = response} <-
             Backplane.HTTPClient.post(
               Keyword.put(options, :url, "http://localhost/v1/#{operation}")
             ) do
        on_chunk.(body)
        {:ok, response}
      end
    else
      {:ok,
       Backplane.LLM.Router.memory_request(operation, options[:json], options[:headers], on_chunk)}
    end
  end

  def post(:embedding, options) do
    if Keyword.has_key?(options, :adapter) do
      Backplane.HTTPClient.post(Keyword.put(options, :url, "http://localhost/v1/embeddings"))
    else
      internal_request(options)
    end
  end

  # Keep response messages isolated from the calling agent and bound the whole request.
  defp internal_request(options) do
    task =
      Task.Supervisor.async_nolink(Backplane.Memory.Distill.TaskSupervisor, fn ->
        Backplane.LLM.Router.memory_request(:embedding, options[:json], options[:headers])
      end)

    case Task.yield(task, options[:receive_timeout]) || Task.shutdown(task, :brutal_kill) do
      {:ok, response} -> {:ok, response}
      {:exit, _} -> {:error, %Backplane.HTTPClient.Error{reason: :closed}}
      nil -> {:error, %Backplane.HTTPClient.Error{reason: :timeout}}
    end
  end
end
