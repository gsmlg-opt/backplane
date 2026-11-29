defmodule Backplane.Oauth.Ecto.AccessTokens do
  @moduledoc false
  @behaviour Backplane.Oauth.AccessTokens

  import Backplane.Oauth.Config, only: [repo: 0]
  import Backplane.Oauth.Ecto.OauthMapper, only: [to_oauth_schema: 1]
  import Ecto.Query, only: [from: 2]

  alias Backplane.Oauth.Ecto.QueryOptions
  alias Backplane.Oauth.Ecto.Errors
  alias Backplane.Oauth.Ecto.Exchange
  alias Backplane.Oauth.Ecto.RefreshFamily
  alias Backplane.Oauth.Ecto.Token
  alias Backplane.Oauth.Ecto.TokenStore
  alias Backplane.Oauth
  alias Backplane.Oauth.Client

  @impl Backplane.Oauth.AccessTokens
  def get_by([{key, value}] = attrs)
      when key in [:value, :refresh_token] and is_binary(value) do
    query = from token in Token, where: token.type == "access_token"

    with %Token{} = token <- repo().get_by(query, attrs, QueryOptions.credentials()),
         {:ok, token} <- token |> to_oauth_schema() |> TokenStore.maybe_put() do
      token
    end
  end

  def get_by(_), do: nil

  @impl Backplane.Oauth.AccessTokens
  def create(%{client: %Client{} = client} = params, refresh_token: true)
      when not is_map_key(params, :family_id) do
    with {:ok, token} <-
           Exchange.transaction(fn ->
             with {:ok, family} <- RefreshFamily.create(client, params[:sub]) do
               params
               |> Map.merge(%{family_id: family.id, generation: family.generation})
               |> create(refresh_token: true)
             end
           end) do
      TokenStore.maybe_put(token)
    end
  end

  def create(
        %{client: %Client{id: client_id, access_token_ttl: access_token_ttl}, scope: scope} =
          params,
        options
      ) do
    sub = params[:sub]
    state = params[:state]
    redirect_uri = params[:redirect_uri]
    previous_token = params[:previous_token]
    previous_code = params[:previous_code]
    resource_owner = params[:resource_owner]

    token_attributes = %{
      client_id: client_id,
      sub: sub,
      redirect_uri: redirect_uri,
      state: state,
      scope: scope,
      access_token_ttl: access_token_ttl,
      previous_token: previous_token,
      previous_code: previous_code,
      authenticated_at: params[:authenticated_at],
      authentication_methods: params[:authentication_methods],
      family_id: params[:family_id],
      generation: params[:generation]
    }

    changeset =
      apply(
        Token,
        changeset_method(options),
        [%Token{resource_owner: resource_owner}, token_attributes]
      )

    with {:ok, token} <- repo().insert(changeset, QueryOptions.credentials()),
         {:ok, token} <- token |> to_oauth_schema() |> TokenStore.maybe_put() do
      {:ok, token}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        error_message = Errors.message_from_changeset(changeset)

        {:error, "Could not create access token : #{error_message}"}
    end
  end

  defp changeset_method(refresh_token: true), do: :changeset_with_refresh_token
  defp changeset_method(_options), do: :changeset

  def revoke_refresh_family(%Oauth.Token{family_id: family_id} = token)
      when is_binary(family_id) do
    with {:ok, :revoked} <- RefreshFamily.revoke(family_id) do
      TokenStore.invalidate(token)
    end
  end

  def revoke_refresh_family(token), do: revoke(token)

  @impl Backplane.Oauth.AccessTokens
  def revoke(%Oauth.Token{client: client, value: value}) do
    with %Token{} = token <-
           repo().get_by(Token, [client_id: client.id, value: value], QueryOptions.credentials()),
         {:ok, token} <-
           token
           |> Token.revoke_changeset()
           |> repo().update() do
      TokenStore.invalidate(to_oauth_schema(token))
    else
      nil -> {:error, "Token not found."}
      error -> error
    end
  end

  @impl Backplane.Oauth.AccessTokens
  def revoke_refresh_token(%Oauth.Token{client: client, value: value}) do
    with %Token{} = token <-
           repo().get_by(Token, [client_id: client.id, value: value], QueryOptions.credentials()),
         {:ok, token} <-
           token
           |> Token.revoke_refresh_token_changeset()
           |> repo().update() do
      TokenStore.invalidate(to_oauth_schema(token))
    else
      nil -> {:error, "Token not found."}
      error -> error
    end
  end
end
