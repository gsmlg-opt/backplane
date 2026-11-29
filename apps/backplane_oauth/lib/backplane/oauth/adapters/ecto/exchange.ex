defmodule Backplane.Oauth.Ecto.Exchange do
  @moduledoc false

  import Backplane.Oauth.Config, only: [repo: 0]
  import Backplane.Oauth.Ecto.OauthMapper, only: [to_oauth_schema: 1]
  import Ecto.Query

  alias Backplane.Oauth.Ecto.QueryOptions

  alias Backplane.Oauth.{
    Authorization,
    AuthorizationCodeRequest,
    Client,
    Error,
    IdToken,
    RefreshTokenRequest,
    Scope
  }

  alias Backplane.Oauth.Ecto.{AccessTokens, RefreshFamily, Token}

  def token(%AuthorizationCodeRequest{} = request, options) do
    transaction(fn ->
      with {:ok, authorization} <- Authorization.preauthorize(request),
           %Token{} = row <- lock_token(id: authorization.code.id),
           :ok <- ensure_valid_code(row),
           {:ok, context} <- validate(options, authorization.code),
           {:ok, _consumed} <- repo().update(Token.revoke_changeset(row)),
           {:ok, successor} <-
             AccessTokens.create(
               %{
                 client: authorization.client,
                 sub: authorization.sub,
                 scope: authorization.scope,
                 redirect_uri: authorization.redirect_uri,
                 previous_code: row.value,
                 authenticated_at: row.authenticated_at,
                 authentication_methods: row.authentication_methods
               },
               refresh_token: Client.grant_type_supported?(authorization.client, "refresh_token")
             ),
           {:ok, tokens} <- token_response(successor, row.nonce),
           :ok <- persist(options, successor, context) do
        {:ok, tokens}
      else
        nil -> invalid_code()
        {:error, _} = error -> error
      end
    end)
  end

  def token(%RefreshTokenRequest{} = request, options) do
    transaction(fn ->
      with {:ok, client} <- authenticate_refresh_client(request),
           %Token{family_id: family_id} when is_binary(family_id) <-
             repo().get_by(
               Token,
               [type: "access_token", client_id: client.id, refresh_token: request.refresh_token],
               QueryOptions.credentials()
             ),
           %RefreshFamily{} = family <- RefreshFamily.lock(family_id),
           true <- RefreshFamily.active?(family),
           %Token{} = row <-
             lock_token(
               type: "access_token",
               client_id: client.id,
               refresh_token: request.refresh_token,
               family_id: family.id
             ),
           predecessor = %{to_oauth_schema(row) | client: client},
           {:ok, scope} <-
             Authorization.Scope.authorize(
               scope: request.scope || row.scope,
               against: %{token: predecessor}
             ),
           {:ok, context} <- validate(options, predecessor) do
        rotate_or_revoke(row, predecessor, family, scope, context, options)
      else
        {:error, _} = error -> error
        _invalid -> invalid_refresh()
      end
    end)
    |> case do
      {:ok, :refresh_replay} -> invalid_refresh()
      result -> result
    end
  end

  defp authenticate_refresh_client(request) do
    Authorization.Client.authorize(
      id: request.client_id,
      source: request.client_authentication,
      grant_type: request.grant_type
    )
  end

  defp rotate_or_revoke(row, predecessor, family, scope, context, options) do
    cond do
      row.generation < family.generation ->
        with :ok <- RefreshFamily.revoke_locked(family),
             :ok <- Keyword.get(options, :replay, fn _ -> :ok end).(predecessor) do
          {:ok, :refresh_replay}
        end

      row.generation != family.generation ->
        invalid_refresh()

      Backplane.Oauth.Token.ensure_valid(predecessor, :refresh_token) != :ok ->
        invalid_refresh()

      true ->
        rotate(row, predecessor, family, scope, context, options)
    end
  end

  defp rotate(row, predecessor, family, scope, context, options) do
    with {:ok, _consumed} <- repo().update(Token.revoke_refresh_token_changeset(row)),
         {:ok, family} <- RefreshFamily.advance(family, predecessor.client),
         {:ok, successor} <-
           AccessTokens.create(
             %{
               client: predecessor.client,
               sub: predecessor.sub,
               scope: scope,
               previous_token: row.value,
               authenticated_at: row.authenticated_at,
               authentication_methods: row.authentication_methods,
               family_id: family.id,
               generation: family.generation
             },
             refresh_token: true
           ),
         :ok <- persist(options, successor, context) do
      {:ok, %{token: successor}}
    end
  end

  defp ensure_valid_code(%Token{revoked_at: nil, expires_at: expires_at})
       when is_integer(expires_at) do
    case System.system_time(:second) < expires_at do
      true -> :ok
      false -> invalid_code()
    end
  end

  defp ensure_valid_code(_row), do: invalid_code()

  defp lock_token(filters) do
    Token
    |> where(^filters)
    |> lock("FOR UPDATE")
    |> repo().one(QueryOptions.credentials())
  end

  defp validate(options, predecessor) do
    Keyword.get(options, :validate, fn _ -> {:ok, nil} end).(predecessor)
  end

  defp persist(options, successor, context) do
    Keyword.get(options, :persist, fn _, _ -> :ok end).(successor, context)
  end

  defp token_response(token, nonce) do
    if Scope.openid().name in Scope.split(token.scope) do
      with %Backplane.Oauth.Token{} = id_token <- IdToken.generate(%{token: token}, nonce) do
        {:ok, %{token: token, id_token: id_token}}
      end
    else
      {:ok, %{token: token}}
    end
  end

  defp invalid_code do
    invalid_grant("Given authorization code is invalid, revoked, or expired.")
  end

  defp invalid_refresh do
    invalid_grant("Given refresh token is invalid, revoked, or expired.")
  end

  defp invalid_grant(description) do
    {:error, %Error{status: :bad_request, error: :invalid_grant, error_description: description}}
  end

  def transaction(fun) do
    repo().transaction(fn ->
      case fun.() do
        {:ok, result} -> result
        {:error, reason} -> repo().rollback(reason)
      end
    end)
  end
end
