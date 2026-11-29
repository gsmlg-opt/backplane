defmodule Backplane.Oauth.Ecto.Codes do
  @moduledoc false
  @behaviour Backplane.Oauth.Codes

  import Backplane.Oauth.Config, only: [repo: 0, require_s256_pkce?: 0]
  import Backplane.Oauth.Ecto.OauthMapper, only: [to_oauth_schema: 1]

  alias Backplane.Oauth.Ecto.QueryOptions
  alias Backplane.Oauth.Ecto.Errors
  alias Backplane.Oauth.Ecto.Token
  alias Backplane.Oauth.Ecto.TokenStore
  alias Backplane.Oauth

  @impl Backplane.Oauth.Codes
  def get_by(value: value, redirect_uri: redirect_uri) do
    with %Token{} = token <-
           repo().get_by(
             Token,
             [type: "code", value: value, redirect_uri: redirect_uri],
             QueryOptions.credentials()
           ),
         {:ok, token} <- token |> to_oauth_schema() |> TokenStore.maybe_put() do
      token
    end
  end

  @impl Backplane.Oauth.Codes
  def create(
        %{
          client:
            %Oauth.Client{
              id: client_id,
              authorization_code_ttl: authorization_code_ttl
            } = client,
          resource_owner: resource_owner,
          redirect_uri: redirect_uri,
          scope: scope,
          state: state,
          code_challenge: code_challenge,
          code_challenge_method: code_challenge_method
        } = params
      ) do
    sub = params[:sub]

    changeset =
      apply(Token, changeset_method(client), [
        %Token{resource_owner: resource_owner},
        %{
          client_id: client_id,
          sub: sub,
          redirect_uri: redirect_uri,
          state: state,
          nonce: params[:nonce],
          scope: scope,
          authorization_code_ttl: authorization_code_ttl,
          code_challenge: code_challenge,
          code_challenge_method: code_challenge_method,
          authenticated_at: resource_owner && resource_owner.authenticated_at,
          authentication_methods: resource_owner && resource_owner.authentication_methods
        }
      ])

    with {:ok, token} <- repo().insert(changeset, QueryOptions.credentials()),
         {:ok, token} <- TokenStore.maybe_put(to_oauth_schema(token)) do
      {:ok, token}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        error_message = Errors.message_from_changeset(changeset)

        {:error, "Could not create code : #{error_message}"}
    end
  end

  defp changeset_method(%Oauth.Client{pkce: pkce}) do
    if pkce or require_s256_pkce?(), do: :pkce_code_changeset, else: :code_changeset
  end

  @impl Backplane.Oauth.Codes
  def revoke(%Oauth.Token{value: value, client: client} = code) do
    with %Token{} = token <-
           repo().get_by(
             Token,
             [client_id: client.id, type: "code", value: value],
             QueryOptions.credentials()
           ),
         {:ok, token} <-
           Token.revoke_changeset(token)
           |> repo().update(),
         {:ok, _token} <- TokenStore.invalidate(code) do
      {:ok, token}
    else
      nil ->
        {:error, "Code not found."}

      error ->
        error
    end
  end

  @impl Backplane.Oauth.Codes
  def revoke_previous_token(%Oauth.Token{value: value} = code) do
    with %Token{} = previous_token <-
           repo().get_by(Token, [previous_code: value], QueryOptions.credentials()),
         {:ok, _token} <-
           Token.revoke_changeset(previous_token)
           |> repo().update() do
      {:ok, code}
    end
  end
end
