defmodule Backplane.Oauth.Config do
  @moduledoc """
  Utilities to access Backplane OAuth configuration ad set defaults.

  Backplane OAuth configuration can be set as following in `config.exs` overriding following default configuration
  ```
  config :backplane_oauth, Backplane.Oauth,
    repo: MyApp.Repo, # mandatory
    cache_backend: Backplane.Oauth.Cache,
    cache_credentials: true,
    contexts: [
      access_tokens: Backplane.Oauth.Ecto.AccessTokens,
      clients: Backplane.Oauth.Ecto.Clients,
      codes: Backplane.Oauth.Ecto.Codes,
      exchange: Backplane.Oauth.Ecto.Exchange,
      resource_owners: MyApp.ResourceOwners, # mandatory for user flows
      scopes: Backplane.Oauth.Ecto.Scopes
    ],
    max_ttl: [
      authorization_code: 60,
      access_token: 60 * 60 * 24,
      id_token: 60 * 60 * 24,
      refresh_token: 60 * 60 * 24 * 30
    ],
    token_generator: Backplane.Oauth.SecureToken,
    refresh_family_max_ttl: 90 * 24 * 60 * 60,
    require_s256_pkce: false,
    issuer: "boruta"
  ```

  Use an exchange adapter consistent with your code and token storage. It
  must atomically consume the predecessor, create the successor, and invoke
  application persistence hooks before committing.

  Set `:cache_credentials` to `false` at startup to keep OAuth clients, codes,
  and tokens out of cache storage and cache telemetry. The Ecto adapter uses
  the repository for all credential lookups in this mode.
  """

  @defaults cache_backend: Backplane.Oauth.Cache,
            cache_credentials: true,
            contexts: [
              access_tokens: Backplane.Oauth.Ecto.AccessTokens,
              clients: Backplane.Oauth.Ecto.Clients,
              codes: Backplane.Oauth.Ecto.Codes,
              exchange: Backplane.Oauth.Ecto.Exchange,
              resource_owners: nil,
              scopes: Backplane.Oauth.Ecto.Scopes
            ],
            max_ttl: [
              authorization_code: 60,
              access_token: 60 * 60 * 24,
              id_token: 60 * 60 * 24,
              refresh_token: 60 * 60 * 24 * 30
            ],
            token_generator: Backplane.Oauth.SecureToken,
            refresh_family_max_ttl: 90 * 24 * 60 * 60,
            require_s256_pkce: false,
            issuer: "boruta"

  @spec repo() :: module()
  @doc false
  def repo do
    Keyword.fetch!(oauth_config(), :repo)
  end

  @spec cache_backend() :: module()
  @doc false
  def cache_backend do
    Keyword.fetch!(oauth_config(), :cache_backend)
  end

  @doc false
  def cache_credentials?, do: Keyword.fetch!(oauth_config(), :cache_credentials)

  @spec access_token_max_ttl() :: integer()
  @doc false
  def access_token_max_ttl, do: max_ttl!(:access_token)

  @spec authorization_code_max_ttl() :: integer()
  @doc false
  def authorization_code_max_ttl, do: max_ttl!(:authorization_code)

  @spec id_token_max_ttl() :: integer()
  @doc false
  def id_token_max_ttl, do: max_ttl!(:id_token)

  @spec refresh_token_max_ttl() :: integer()
  @doc false
  def refresh_token_max_ttl, do: max_ttl!(:refresh_token)

  defp max_ttl!(type) do
    ttl = Keyword.fetch!(oauth_config(), :max_ttl) |> Keyword.fetch!(type)

    if is_integer(ttl) and ttl > 0 do
      ttl
    else
      raise ArgumentError, "Invalid OAuth lifetime limit for #{type}."
    end
  end

  @doc "Checks the current issuance limits against a persisted client."
  def client_ttls_valid?(client) do
    valid_ttl?(client.authorization_code_ttl, authorization_code_max_ttl()) and
      valid_ttl?(client.access_token_ttl, access_token_max_ttl()) and
      valid_ttl?(client.refresh_token_ttl, refresh_token_max_ttl()) and
      valid_ttl?(client.id_token_ttl, id_token_max_ttl())
  end

  defp valid_ttl?(ttl, max_ttl), do: is_integer(ttl) and ttl > 0 and ttl <= max_ttl

  @spec token_generator() :: module()
  @doc false
  def token_generator do
    Keyword.fetch!(oauth_config(), :token_generator)
  end

  @spec access_tokens() :: module()
  @doc false
  def access_tokens do
    Keyword.fetch!(oauth_config(), :contexts)[:access_tokens]
  end

  @spec clients() :: module()
  @doc false
  def clients do
    Keyword.fetch!(oauth_config(), :contexts)[:clients]
  end

  @spec codes() :: module()
  @doc false
  def codes do
    Keyword.fetch!(oauth_config(), :contexts)[:codes]
  end

  @doc false
  def exchange, do: Keyword.fetch!(oauth_config(), :contexts)[:exchange]

  @doc false
  def refresh_family_max_ttl, do: Keyword.fetch!(oauth_config(), :refresh_family_max_ttl)

  @doc false
  def require_s256_pkce?, do: Keyword.fetch!(oauth_config(), :require_s256_pkce)

  @spec scopes() :: module()
  @doc false
  def scopes do
    Keyword.fetch!(oauth_config(), :contexts)[:scopes]
  end

  @spec resource_owners() :: module()
  @doc false
  def resource_owners do
    case Keyword.fetch!(oauth_config(), :contexts)[:resource_owners] do
      nil ->
        raise """
        Missing configuration for resource_owners context. You can set your own
        `Backplane.Oauth.ResourceOwners` behaviour implementation in config:

          config :backplane_oauth, Backplane.Oauth,
            repo: MyApp.Repo,
            contexts: [
              resource_owners: MyApp.ResourceOwners
            ]
        """

      module ->
        module
    end
  end

  @spec http_adapter() :: term() | nil
  @doc false
  # Optional `HTTP.Adapter` selection for outbound JWKS and request object
  # fetches; tests set `http_adapter: {HTTP.Test, name}`.
  def http_adapter do
    Keyword.get(oauth_config(), :http_adapter)
  end

  @spec issuer() :: String.t()
  @doc false
  def issuer do
    Keyword.fetch!(oauth_config(), :issuer)
  end

  @spec oauth_config() :: keyword()
  @doc false
  defp oauth_config do
    Keyword.merge(
      @defaults,
      Application.get_env(:backplane_oauth, Backplane.Oauth) || [],
      fn _, a, b ->
        if Keyword.keyword?(a) && Keyword.keyword?(b) do
          Keyword.merge(a, b)
        else
          b
        end
      end
    )
  end
end
