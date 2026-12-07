defmodule Backplane.Monitor.ApiUsageFetcher do
  @moduledoc "Resolves vaulted API keys and returns secret-free provider usage snapshots."

  alias Backplane.HTTPClient
  alias Backplane.OutboundProxies
  alias Backplane.Monitor.{ApiAccount, ApiAccounts}
  alias Backplane.Monitor.Providers.{DeepSeek, OpenAI, OpenRouter}
  alias Backplane.Monitor.Providers.{Exa, Firecrawl, Tavily}
  alias Backplane.Settings.Encryption
  alias Backplane.Settings.Credentials.Vault

  @credential_kinds ApiAccounts.credential_kinds()

  @type proxy :: Backplane.HTTPClient.Proxy.t() | nil
  @type reason ::
          :provider_not_supported
          | :outbound_proxy_unavailable
          | :credential_not_found
          | :invalid_credential_kind
          | :invalid_credential_auth_type
          | :invalid_credential
          | :decryption_failed
          | :invalid_response
          | :request_failed
          | :invalid_organization
          | {:http_error, integer()}
  @type balance :: %{
          currency: String.t(),
          total_balance: String.t(),
          granted_balance: String.t() | nil,
          topped_up_balance: String.t() | nil
        }
  @type usage :: %{label: String.t(), amount: String.t(), currency: String.t()}
  @type limit :: %{
          amount: String.t() | nil,
          remaining: String.t() | nil,
          currency: String.t(),
          reset: String.t() | nil
        }
  @type warning ::
          {:account_credits, reason()}
          | {:usage_unavailable, atom()}
          | {:account_balance, :not_supported}
          | {:organization_costs | :organization_usage, reason()}
  @type metric :: %{label: String.t(), amount: String.t(), unit: String.t()}
  @type data :: %{
          optional(:metrics) => [metric()],
          balances: [balance()],
          usage: [usage()],
          limit: limit() | nil,
          is_available: boolean() | nil,
          warnings: [warning()]
        }

  @spec fetch_usage(ApiAccount.t()) :: {:ok, data()} | {:error, reason()}
  def fetch_usage(%ApiAccount{} = account) do
    if account.provider in ApiAccount.providers() do
      with {:ok, proxy} <- OutboundProxies.resolve(account),
           {:ok, key} <- resolve_credential(account.credential_name) do
        fetch_provider(account, key, proxy)
      end
    else
      {:error, :provider_not_supported}
    end
  end

  defp fetch_provider(%{provider: "openrouter"} = account, key, proxy) do
    management_key =
      case account.management_credential_name do
        nil -> nil
        name -> resolve_credential(name)
      end

    OpenRouter.fetch(key, management_key, proxy)
  end

  defp fetch_provider(%{provider: "deepseek"}, key, proxy), do: DeepSeek.fetch(key, proxy)

  defp fetch_provider(%{provider: "openai", organization_id: org}, key, proxy),
    do: OpenAI.fetch(key, org, DateTime.utc_now(), proxy)

  defp fetch_provider(%{provider: "exa"}, _key, _proxy), do: Exa.fetch()
  defp fetch_provider(%{provider: "tavily"}, key, proxy), do: Tavily.fetch(key, proxy)
  defp fetch_provider(%{provider: "firecrawl"}, key, proxy), do: Firecrawl.fetch(key, proxy)

  defp resolve_credential(name) when is_binary(name) do
    case Vault.get(name) do
      nil ->
        {:error, :credential_not_found}

      %{kind: kind} when kind not in @credential_kinds ->
        {:error, :invalid_credential_kind}

      %{encrypted_value: encrypted} = credential ->
        if ApiAccounts.api_key_credential?(credential) do
          with {:ok, key} <- Encryption.decrypt(encrypted) do
            if key != "" and not String.match?(key, ~r/\s/),
              do: {:ok, key},
              else: {:error, :invalid_credential}
          end
        else
          {:error, :invalid_credential_auth_type}
        end
    end
  rescue
    _exception -> {:error, :decryption_failed}
  end

  defp resolve_credential(_name), do: {:error, :credential_not_found}

  @doc false
  @spec request(atom(), String.t(), String.t(), String.t(), [{String.t(), String.t()}], proxy()) ::
          {:ok, map()} | {:error, reason()}
  def request(option, url, key, auth_header \\ "authorization", extra_headers \\ [], proxy \\ nil) do
    options =
      :backplane_monitor
      |> Application.get_env(option, [])
      |> Keyword.take([:adapter])
      |> Keyword.merge(
        url: url,
        headers:
          [{auth_header, if(auth_header == "x-api-key", do: key, else: "Bearer #{key}")}] ++
            extra_headers,
        proxy: proxy,
        redirect: false,
        retry: false,
        # Bounded deadlines carried over from the former Finch pool settings:
        # 5 s connect, 15 s for the whole request.
        receive_timeout: 15_000,
        connect_options: [timeout: 5_000],
        decode_body: false
      )

    case HTTPClient.get(options) do
      {:ok, %{status: 200, body: body}} when is_binary(body) ->
        case Formata.JSON.decode(body, floats: &Decimal.new/1) do
          {:ok, data} when is_map(data) -> {:ok, data}
          _other -> {:error, :invalid_response}
        end

      {:ok, %{status: 200}} ->
        {:error, :invalid_response}

      {:ok, %{status: status}} ->
        {:error, {:http_error, status}}

      {:error, _error} ->
        {:error, :request_failed}
    end
  rescue
    _exception -> {:error, :request_failed}
  catch
    :exit, _reason -> {:error, :request_failed}
  end

  @doc false
  @spec amount(term(), :number | :string) :: {:ok, String.t() | nil} | {:error, :invalid_response}
  def amount(nil, _type), do: {:ok, nil}

  def amount(value, :number) when is_integer(value), do: {:ok, Integer.to_string(value)}

  def amount(%Decimal{coef: coefficient} = value, :number) when is_integer(coefficient) do
    {:ok, Decimal.to_string(value, :normal)}
  end

  def amount(value, :string) when is_binary(value) do
    case Decimal.parse(value) do
      {%Decimal{coef: coefficient} = decimal, ""} when is_integer(coefficient) ->
        {:ok, Decimal.to_string(decimal, :normal)}

      _other ->
        {:error, :invalid_response}
    end
  end

  def amount(_value, _type), do: {:error, :invalid_response}
end
