defmodule Backplane.Monitor.Providers.ClaudeCode do
  @moduledoc """
  Fetches Claude Code usage from Anthropic OAuth credentials.
  """

  alias Backplane.HTTPClient
  alias Backplane.HTTPClient.Response

  @provider "claude_code"
  @default_usage_url "https://api.anthropic.com/api/oauth/usage"
  @anthropic_beta "oauth-2025-04-20"
  @default_receive_timeout 15_000

  @doc "Fetch Claude Code usage with an Anthropic OAuth access token."
  @spec fetch_oauth(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def fetch_oauth(access_token, config \\ %{}, opts \\ [])
      when is_binary(access_token) and is_map(config) do
    access_token = String.trim(access_token)

    if access_token == "" do
      {:error, :missing_access_token}
    else
      request_oauth_usage(access_token, config, opts)
    end
  end

  defp request_oauth_usage(access_token, config, opts) do
    url = config_value(config, "api_url") || @default_usage_url

    case HTTPClient.get(
           url,
           [
             headers: oauth_headers(access_token),
             receive_timeout: @default_receive_timeout,
             retry: false
           ] ++ Keyword.merge(http_options(), opts)
         ) do
      {:ok, %Response{status: 200, body: body}} when is_map(body) ->
        {:ok, %{provider: @provider, usage: body}}

      {:ok, %Response{status: 200}} ->
        {:error, :invalid_usage_response}

      {:ok, %Response{status: 401}} ->
        {:error, :unauthorized}

      {:ok, %Response{status: 429}} ->
        {:error, :rate_limited}

      {:ok, %Response{status: status, body: body}} ->
        {:error, {:api_error, status, body}}

      {:error, reason} ->
        {:error, {:request_failed, reason}}
    end
  end

  defp oauth_headers(access_token) do
    [
      {"authorization", "Bearer #{access_token}"},
      {"anthropic-beta", @anthropic_beta},
      {"accept", "application/json"}
    ]
  end

  defp config_value(map, key) when is_map(map) and is_binary(key) do
    map
    |> Map.get(key, Map.get(map, String.to_atom(key)))
    |> normalize_optional_string()
  end

  defp http_options do
    Application.get_env(:backplane, :claude_code_monitor_http_options, [])
  end

  defp normalize_optional_string(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  defp normalize_optional_string(value), do: value
end
