defmodule Backplane.Monitor.UsageFetcher do
  @moduledoc """
  Dispatches usage queries to provider-specific modules.

  Decrypts the plan's credential and delegates to the appropriate provider
  module to fetch live usage data.
  """

  alias Backplane.OutboundProxies
  alias Backplane.Monitor.Plan
  alias Backplane.Monitor.Providers.{ClaudeCode, GoogleAntigravity, MiniMax, OpenAICodex, ZAI}
  alias Backplane.Settings.Encryption
  alias Backplane.Settings.Credentials
  alias Backplane.Settings.Credentials.Vault

  @doc """
  Fetch usage data for a plan.

  Returns `{:ok, usage_data}` or `{:error, reason}`.
  """
  @spec fetch_usage(Plan.t()) :: {:ok, map()} | {:error, term()}
  def fetch_usage(%Plan{provider: provider} = plan) do
    if Plan.provider_supported?(provider) do
      with {:ok, proxy} <- OutboundProxies.resolve(plan) do
        fetch_provider(plan, proxy: proxy)
      end
    else
      {:error, :provider_not_supported}
    end
  end

  defp fetch_provider(
         %Plan{provider: "claude_code", credential_name: credential_name, config: config},
         opts
       ) do
    with {:ok, _credential} <- claude_code_credential(credential_name),
         {:ok, access_token} <- Credentials.fetch(credential_name, opts) do
      ClaudeCode.fetch_oauth(access_token, config || %{}, opts)
    end
  end

  defp fetch_provider(
         %Plan{provider: "openai_codex", credential_name: credential_name, config: config},
         opts
       ) do
    with {:ok, credential} <- openai_codex_credential(credential_name),
         {:ok, _status} <- Credentials.refresh_oauth_token(credential_name, opts),
         {:ok, credential} <- openai_codex_credential(credential.name),
         {:ok, access_token} <- Credentials.fetch(credential_name, opts) do
      config = openai_codex_config(config || %{}, credential)

      case OpenAICodex.fetch(access_token, config, opts) do
        {:error, :unauthorized} -> retry_openai_codex_usage(credential_name, config, opts)
        result -> result
      end
    end
  end

  defp fetch_provider(
         %Plan{provider: "google_ai", credential_name: credential_name, config: config},
         opts
       ) do
    with {:ok, _credential} <- google_antigravity_credential(credential_name),
         {:ok, _status} <- Credentials.refresh_oauth_token(credential_name, opts),
         {:ok, access_token} <- Credentials.fetch(credential_name, opts) do
      config = config || %{}

      case GoogleAntigravity.fetch(access_token, config, opts) do
        {:error, :unauthorized} -> retry_google_antigravity_usage(credential_name, config, opts)
        result -> result
      end
    end
  end

  defp fetch_provider(
         %Plan{provider: provider, credential_name: credential_name, config: config},
         opts
       ) do
    with {:ok, key} <- Credentials.fetch(credential_name, opts) do
      case provider do
        "zai" -> ZAI.fetch(key, config, opts)
        "minimax" -> MiniMax.fetch(key, config, opts)
      end
    end
  end

  defp claude_code_credential(credential_name) do
    case Vault.get(credential_name) do
      nil ->
        {:error, :not_found}

      %{metadata: %{"auth_type" => "anthropic_oauth"}} = credential ->
        {:ok, credential}

      %{kind: "llm", metadata: metadata} ->
        auth_type = (metadata || %{})["auth_type"] || "api_key"
        {:error, {:invalid_credential_auth_type, auth_type, "anthropic_oauth"}}

      %{kind: kind} ->
        {:error, {:invalid_credential_kind, kind, "anthropic_oauth"}}
    end
  end

  defp openai_codex_credential(credential_name) do
    case Vault.get(credential_name) do
      nil ->
        {:error, :not_found}

      %{metadata: %{"auth_type" => "openai_oauth"}} = credential ->
        {:ok, credential}

      %{metadata: metadata} ->
        auth_type = (metadata || %{})["auth_type"] || "api_key"
        {:error, {:invalid_credential_auth_type, auth_type, "openai_oauth"}}
    end
  end

  defp retry_openai_codex_usage(credential_name, config, opts) do
    Credentials.invalidate_token(credential_name)

    with {:ok, _status} <-
           Credentials.refresh_oauth_token(
             credential_name,
             Keyword.put(opts, :refresh_interval_ms, 0)
           ),
         {:ok, access_token} <- Credentials.fetch(credential_name, opts) do
      OpenAICodex.fetch(access_token, config, opts)
    end
  end

  defp google_antigravity_credential(credential_name) do
    case Vault.get(credential_name) do
      nil ->
        {:error, :not_found}

      %{metadata: %{"auth_type" => "google_oauth"}} = credential ->
        {:ok, credential}

      %{metadata: metadata} ->
        auth_type = (metadata || %{})["auth_type"] || "api_key"
        {:error, {:invalid_credential_auth_type, auth_type, "google_oauth"}}
    end
  end

  defp retry_google_antigravity_usage(credential_name, config, opts) do
    Credentials.invalidate_token(credential_name)

    with {:ok, _status} <-
           Credentials.refresh_oauth_token(
             credential_name,
             Keyword.merge(opts, refresh_interval_ms: 0, force: true)
           ),
         {:ok, access_token} <- Credentials.fetch(credential_name, opts) do
      GoogleAntigravity.fetch(access_token, config, opts)
    end
  end

  defp openai_codex_config(config, credential) do
    metadata = credential.metadata || %{}

    account_id =
      config_value(config, "chatgpt_account_id") ||
        config_value(config, "account_id") ||
        config_value(metadata, "account_id") ||
        config_value(metadata, "chatgpt_account_id") ||
        openai_codex_account_id_from_blob(credential)

    maybe_put_missing(config, "chatgpt_account_id", account_id)
  end

  defp openai_codex_account_id_from_blob(%{encrypted_value: encrypted}) do
    with {:ok, raw} <- Encryption.decrypt(encrypted),
         {:ok, tokens} when is_map(tokens) <- Formata.JSON.decode(raw) do
      account_id_from_tokens(tokens)
    else
      _ -> nil
    end
  end

  defp account_id_from_tokens(tokens) do
    config_value(tokens, "chatgpt_account_id") ||
      config_value(tokens, "account_id") ||
      tokens
      |> config_value("tokens")
      |> account_id_from_wrapped_tokens() ||
      account_id_from_token_claims(tokens)
  end

  defp account_id_from_wrapped_tokens(tokens) when is_map(tokens) do
    config_value(tokens, "chatgpt_account_id") ||
      config_value(tokens, "account_id") ||
      account_id_from_token_claims(tokens)
  end

  defp account_id_from_wrapped_tokens(_), do: nil

  defp account_id_from_token_claims(tokens) when is_map(tokens) do
    tokens
    |> token_claim_sources()
    |> Enum.find_value(fn token ->
      token
      |> decode_jwt_claims()
      |> first_deep_claim(["chatgpt_account_id", "account_id"])
    end)
  end

  defp token_claim_sources(tokens) do
    [
      config_value(tokens, "id_token"),
      config_value(tokens, "access_token")
    ]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
  end

  defp decode_jwt_claims(token) when is_binary(token) do
    with [_header, payload | _] <- String.split(token, "."),
         {:ok, json} <- Base.url_decode64(payload, padding: false),
         {:ok, claims} when is_map(claims) <- Formata.JSON.decode(json) do
      claims
    else
      _ -> %{}
    end
  end

  defp first_deep_claim(map, keys) when is_map(map) do
    Enum.find_value(keys, &config_value(map, &1)) ||
      map
      |> Map.values()
      |> Enum.find_value(&first_deep_claim(&1, keys))
  end

  defp first_deep_claim(list, keys) when is_list(list) do
    Enum.find_value(list, &first_deep_claim(&1, keys))
  end

  defp first_deep_claim(_, _keys), do: nil

  defp maybe_put_missing(config, _key, nil), do: config

  defp maybe_put_missing(config, key, value) do
    if config_value(config, key) do
      config
    else
      Map.put(config, key, value)
    end
  end

  defp config_value(map, key) when is_map(map) and is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, value} ->
        value

      :error ->
        atom_key = String.to_atom(key)
        Map.get(map, atom_key)
    end
  end
end
