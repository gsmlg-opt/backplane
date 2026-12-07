defmodule Backplane.Auth.Tokens do
  @moduledoc """
  JWT signing keys, access-token verification, and token administration for
  Backplane Auth.

  OAuth grant flows (authorize, token, introspect, revoke) are delegated to
  Boruta; this module owns what Boruta does not: the server-wide RS256 signing
  key used for JWT access tokens, local verification of those JWTs, refresh
  token reuse detection with family revocation, and admin-facing token
  management.
  """

  import Ecto.Changeset
  import Ecto.Query

  alias Backplane.Auth.{Accounts, Grants, OAuth, Resources, TokenResources}
  alias Backplane.Auth.Schemas.{SigningKey, User}
  alias Backplane.Repo
  alias Backplane.Settings.Encryption
  alias Backplane.Oauth.Ecto.{Client, QueryOptions, Token}

  @alg "RS256"
  @access_token_ttl 3_600

  ## Signing keys / JWKS

  def ensure_active_signing_key do
    SigningKey
    |> where(active: true)
    |> order_by(desc: :inserted_at)
    |> limit(1)
    |> Repo.one(QueryOptions.credentials())
    |> case do
      %SigningKey{} = key -> {:ok, key}
      nil -> create_signing_key()
    end
  end

  def jwks do
    keys =
      SigningKey
      |> where([key], key.active == true or not is_nil(key.retired_at))
      |> order_by(desc: :active, desc: :inserted_at)
      |> Repo.all(QueryOptions.credentials())
      |> Enum.map(& &1.public_jwk)

    %{"keys" => keys}
  end

  @doc """
  Signs the RS256 JWT value for a Boruta access token.

  Invoked from `Backplane.Auth.AccessTokenGenerator` while Boruta builds the
  token row. `expires_at` is not set on the struct at that point, so `exp` is
  derived from the client's `access_token_ttl`.
  """
  def sign_access_token!(%Token{client_id: client_id, sub: sub, scope: scope} = token) do
    {:ok, key} = ensure_active_signing_key()
    now = System.system_time(:second)
    ttl = token.access_token_ttl || @access_token_ttl

    public_id = Backplane.Oauth.Client.protocol_id(OAuth.get_client(client_id))

    audience =
      case TokenResources.resource_for_lineage(token) do
        {:ok, resource} -> Resources.uri(resource)
        :unbound -> public_id
        {:error, :lineage_not_found} -> raise TokenResources.LineageError
      end

    sign_jwt!(key, %{
      "iss" => Backplane.Oauth.Config.issuer(),
      "sub" => sub,
      "aud" => audience,
      "client_id" => public_id,
      "scope" => scope || "",
      "iat" => now,
      "exp" => now + ttl,
      "jti" => Ecto.UUID.generate()
    })
  end

  ## Access token verification (resource-server side)

  def verify_access_token(token) when is_binary(token) do
    with {:ok, claims} <- verify_jwt(token),
         :ok <- validate_issuer(claims),
         :ok <- validate_not_before(claims),
         :ok <- validate_expiration(claims),
         {:ok, token_record} <- active_access_token(token),
         true <- claims["scope"] == token_record.scope and claims["sub"] == token_record.sub,
         %Client{} = client <- OAuth.get_client(token_record.client_id),
         true <- claims["client_id"] == Backplane.Oauth.Client.protocol_id(client),
         true <- claims["aud"] == token_audience(token_record, client),
         :ok <- validate_token_principals(token_record) do
      {:ok, claims}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_token}
    end
  end

  defp token_audience(token, client) do
    case TokenResources.resource_for_token(token) do
      {:ok, resource} -> Resources.uri(resource)
      :unbound -> Backplane.Oauth.Client.protocol_id(client)
    end
  end

  @doc "Recheck a previously authenticated grant before executing deferred work, without storing a bearer."
  def revalidate_resource_grant(id, client_id, subject, resource, scope) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Token{type: "access_token", sub: ^subject, client_id: ^client_id} = token <-
           Repo.get(Token, id, QueryOptions.credentials()),
         true <- active_token?(token),
         {:ok, ^resource} <- TokenResources.resource_for_token(token),
         {:ok, _} <- Grants.validate(id, client_id, subject, token.scope),
         scopes when is_binary(scopes) <- token.scope,
         true <- Backplane.Clients.scope_matches?(String.split(scopes), scope) do
      :ok
    else
      _ -> {:error, :forbidden}
    end
  end

  @spec verify_resource_access_token(String.t(), Resources.key()) ::
          {:ok, map()} | {:error, :invalid_token} | :not_oauth
  def verify_resource_access_token(encoded, resource) do
    case verify_jwt(encoded) do
      {:ok, claims} ->
        with :ok <- validate_issuer(claims),
             :ok <- validate_expiration(claims),
             :ok <- validate_not_before(claims),
             {:ok, token} <- active_access_token(encoded),
             {:ok, ^resource} <- TokenResources.resource_for_token(token),
             true <- claims["aud"] == Resources.uri(resource),
             {:ok, _} <- Grants.validate(token.id, token.client_id, token.sub, token.scope),
             true <- claims["sub"] == token.sub,
             true <- claims["scope"] == token.scope,
             true <- is_binary(claims["scope"]),
             {:ok, _sub} <- Ecto.UUID.cast(token.sub),
             %User{active: true} = user <- Accounts.get_user(token.sub),
             true <- is_binary(token.client_id),
             %Client{} = client <- OAuth.get_client(token.client_id),
             true <- claims["client_id"] == Backplane.Oauth.Client.protocol_id(client),
             true <- OAuth.client_enabled?(client),
             true <- OAuth.client_allows_resource?(client, resource) do
          {:ok,
           %{
             claims: claims,
             token: token,
             user: user,
             client: client,
             scopes: String.split(claims["scope"], " ", trim: true)
           }}
        else
          _failure -> {:error, :invalid_token}
        end

      {:error, :invalid_token} ->
        :not_oauth
    end
  end

  def find_active_access_token(token) when is_binary(token), do: active_access_token(token)

  ## Admin token management

  def list_tokens(limit \\ 100) when is_integer(limit) and limit > 0 do
    Token
    |> preload(:client)
    |> order_by(desc: :inserted_at)
    |> limit(^limit)
    |> Repo.all(QueryOptions.credentials())
  end

  def revoke_token_by_id(id) when is_binary(id) do
    case Repo.get(Token, id, QueryOptions.credentials()) do
      %Token{} = token -> revoke_token(token)
      nil -> {:error, :not_found}
    end
  end

  ## Internals

  defp create_signing_key do
    kid = "auth-#{Ecto.UUID.generate()}"
    private_key = JOSE.JWK.generate_key({:rsa, 2048, 65_537})
    public_key = JOSE.JWK.to_public(private_key)
    {_type, private_jwk} = JOSE.JWK.to_map(private_key)
    {_type, public_jwk} = JOSE.JWK.to_map(public_key)

    private_jwk = Map.merge(private_jwk, %{"alg" => @alg, "kid" => kid, "use" => "sig"})
    public_jwk = Map.merge(public_jwk, %{"alg" => @alg, "kid" => kid, "use" => "sig"})

    %SigningKey{}
    |> SigningKey.changeset(%{
      kid: kid,
      encrypted_private_jwk: Encryption.encrypt(Formata.JSON.encode!(private_jwk)),
      public_jwk: public_jwk,
      active: true
    })
    |> Repo.insert(QueryOptions.credentials())
  end

  defp sign_jwt!(%SigningKey{} = key, claims) do
    signer = JOSE.JWS.from_map(%{"alg" => @alg, "kid" => key.kid})

    private_jwk!(key)
    |> JOSE.JWK.from_map()
    |> JOSE.JWT.sign(signer, claims)
    |> JOSE.JWS.compact()
    |> elem(1)
  end

  defp verify_jwt(token) do
    if compact_jwt?(token), do: verify_compact_jwt(token), else: {:error, :invalid_token}
  end

  defp compact_jwt?(token) do
    with true <- Backplane.Clients.token_size_valid?(token),
         [header, payload, signature] <- String.split(token, ".", parts: 4),
         true <- signature != "" and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, signature),
         {:ok, header_json} <- Base.url_decode64(header, padding: false),
         {:ok, payload_json} <- Base.url_decode64(payload, padding: false),
         {:ok, %{} = _header} <- Formata.JSON.decode(header_json),
         {:ok, %{} = _claims} <- Formata.JSON.decode(payload_json) do
      true
    else
      _invalid -> false
    end
  end

  defp verify_compact_jwt(token) do
    jwks()
    |> Map.fetch!("keys")
    |> Enum.find_value(fn jwk ->
      case JOSE.JWT.verify_strict(JOSE.JWK.from_map(jwk), [@alg], token) do
        {true, %JOSE.JWT{fields: claims}, _jws} -> {:ok, claims}
        _invalid -> nil
      end
    end)
    |> case do
      {:ok, claims} -> {:ok, claims}
      nil -> {:error, :invalid_token}
    end
  rescue
    _error -> {:error, :invalid_token}
  end

  defp validate_expiration(%{"exp" => exp}) when is_integer(exp) do
    if exp > System.system_time(:second), do: :ok, else: {:error, :expired}
  end

  defp validate_expiration(_claims), do: {:error, :invalid_token}

  defp validate_issuer(%{"iss" => issuer}) do
    if issuer == Backplane.Oauth.Config.issuer(), do: :ok, else: {:error, :invalid_token}
  end

  defp validate_issuer(_claims), do: {:error, :invalid_token}

  defp validate_not_before(%{"nbf" => nbf}) when is_integer(nbf) do
    if nbf <= System.system_time(:second), do: :ok, else: {:error, :invalid_token}
  end

  defp validate_not_before(%{"nbf" => _invalid}), do: {:error, :invalid_token}
  defp validate_not_before(_claims), do: :ok

  defp active_access_token(token) do
    case Repo.get_by(Token, [type: "access_token", value: token], QueryOptions.credentials()) do
      %Token{} = token ->
        if active_token?(token), do: {:ok, token}, else: {:error, :invalid_token}

      nil ->
        {:error, :invalid_token}
    end
  end

  defp validate_token_principals(%Token{} = token) do
    with {:ok, _} <- Grants.validate(token.id, token.client_id, token.sub, token.scope),
         %User{} = user <- Accounts.get_user(token.sub),
         :ok <- validate_active_user(user),
         %Client{} = client <- OAuth.get_client(token.client_id),
         :ok <- validate_active_client(client) do
      :ok
    else
      _invalid -> {:error, :invalid_token}
    end
  end

  defp validate_active_user(%User{active: true}), do: :ok
  defp validate_active_user(%User{active: false}), do: {:error, :resource_owner_inactive}
  defp validate_active_user(_user), do: {:error, :resource_owner_not_found}

  defp validate_active_client(%Client{} = client) do
    if OAuth.client_enabled?(client), do: :ok, else: {:error, :invalid_client}
  end

  defp active_token?(%Token{expires_at: expires_at} = token) when is_integer(expires_at) do
    expires_at > System.system_time(:second) and is_nil(token.revoked_at)
  end

  defp active_token?(%Token{}), do: false

  defp revoke_token(%Token{} = token) do
    result =
      token
      |> change(revoked_at: now(), refresh_token_revoked_at: now())
      |> Repo.update()

    with {:ok, revoked} <- result do
      invalidate_boruta_cache(revoked)
      {:ok, revoked}
    end
  end

  # Clear the optional OAuth cache for consumers that enable it.
  defp invalidate_boruta_cache(%Token{type: type, value: value, refresh_token: refresh_token}) do
    Backplane.Oauth.Ecto.TokenStore.invalidate(%Backplane.Oauth.Token{
      type: type,
      value: value,
      refresh_token: refresh_token
    })
  end

  defp now, do: DateTime.utc_now()

  defp private_jwk!(%SigningKey{encrypted_private_jwk: encrypted}) do
    with {:ok, raw_jwk} <- Encryption.decrypt(encrypted),
         {:ok, private_jwk} <- Formata.JSON.decode(raw_jwk) do
      private_jwk
    else
      _error -> raise "could not decrypt auth signing key"
    end
  end
end
