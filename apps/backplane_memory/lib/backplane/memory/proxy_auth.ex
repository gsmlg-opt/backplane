defmodule Backplane.Memory.ProxyAuth do
  @moduledoc "Routes Memory requests internally or through an explicitly selected gateway credential."

  alias Backplane.Settings
  alias Backplane.Settings.Credentials
  alias Backplane.Settings.Credentials.Vault

  def post(operation, options) do
    with {:ok, options} <- authorize(options) do
      if Keyword.has_key?(options, :auth) or Keyword.has_key?(options, :adapter) do
        Backplane.HTTPClient.post(options)
      else
        internal_request(operation, options)
      end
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

  defp authorize(options) do
    case Settings.get("memory.proxy_credential") do
      value when value in [nil, ""] -> {:ok, options}
      name when is_binary(name) -> authorize_credential(String.trim(name), options)
      _ -> {:error, :proxy_credential_unavailable}
    end
  end

  defp authorize_credential("", options), do: {:ok, options}

  defp authorize_credential(name, options) do
    with %{kind: "service", metadata: metadata} <- Vault.get(name),
         true <- (metadata || %{})["auth_type"] in [nil, "api_key"],
         {:ok, token} when is_binary(token) and token != "" <- Credentials.fetch(name) do
      {:ok, Keyword.put(options, :auth, {:bearer, token})}
    else
      _ -> {:error, :proxy_credential_unavailable}
    end
  end
end
