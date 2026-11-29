defmodule Backplane.Oauth.Ecto.TokenStore do
  @moduledoc false

  import Backplane.Oauth.Config, only: [cache_backend: 0, cache_credentials?: 0, repo: 0]

  alias Backplane.Oauth.Client
  alias Backplane.Oauth.Token

  # Transactional writes never escape into the cache before commit.
  # The cache remains available to existing consumers, while OAuth lookups use
  # authoritative rows for revocation and one-time credential checks.
  def maybe_put(%Token{client: %Client{}, revoked_at: nil, refresh_token_revoked_at: nil} = token) do
    unless repo().in_transaction?(), do: put(token)
    {:ok, token}
  end

  def maybe_put(%Token{} = token), do: {:ok, token}

  @spec get([value: String.t()] | [refresh_token: String.t()]) ::
          {:ok, token :: Backplane.Oauth.Token.t()} | {:error, reason :: String.t()}
  def get(value: value) do
    get_cached(:value, value)
  end

  def get(refresh_token: refresh_token) do
    get_cached(:refresh_token, refresh_token)
  end

  defp get_cached(field, value) do
    if cache_credentials?() do
      case cache_backend().get({Token, field, value}) do
        {:ok, nil} -> {:error, "Not cached."}
        {:ok, %Token{} = token} -> {:ok, token}
      end
    else
      {:error, "Not cached."}
    end
  end

  @spec put(token :: Backplane.Oauth.Token.t()) ::
          {:ok, token :: Backplane.Oauth.Token.t()}
  def put(%Token{} = token) do
    if cache_credentials?() do
      put_cached(token, ttl_ms(token))
    else
      {:ok, token}
    end
  end

  defp ttl_ms(%Token{type: "access_token", client: %Client{access_token_ttl: ttl}}),
    do: ttl * 1000

  defp ttl_ms(%Token{type: "code", client: %Client{authorization_code_ttl: ttl}}),
    do: ttl * 1000

  defp put_cached(token, ttl) do
    with :ok <-
           cache_backend().put({Token, :value, token.value}, token, ttl: ttl),
         :ok <-
           cache_backend().put({Token, :refresh_token, token.refresh_token}, token, ttl: ttl) do
      {:ok, token}
    end
  end

  @spec invalidate(token :: Backplane.Oauth.Token.t()) ::
          {:ok, token :: Backplane.Oauth.Token.t()}
  def invalidate(token) do
    if cache_credentials?(), do: invalidate_cached(token), else: {:ok, token}
  end

  defp invalidate_cached(token) do
    with :ok <- cache_backend().delete({Token, :value, token.value}),
         :ok <- cache_backend().delete({Token, :refresh_token, token.refresh_token}) do
      {:ok, token}
    end
  end
end
