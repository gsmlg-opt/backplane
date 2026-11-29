defmodule Backplane.Oauth.Revoke do
  @moduledoc """
  Access token revocation
  """

  alias Backplane.Oauth.Authorization
  alias Backplane.Oauth.AccessTokensAdapter
  alias Backplane.Oauth.Client
  alias Backplane.Oauth.RevokeRequest
  alias Backplane.Oauth.Token

  @doc """
  Revokes token according to the given `Backplane.Oauth.RevokeRequest`
  ## Examples
      iex> token(%RevokeRequest{
        client_id: "client_id",
        client_secret: "client_secret",
        token: "token"
      })
      :ok
  """
  @spec token(request :: RevokeRequest.t()) ::
          :ok
          | {:error, error :: Backplane.Oauth.Error.t()}
          | {:error, error :: String.t()}
  def token(%RevokeRequest{
        client_id: client_id,
        client_authentication: client_source,
        token: value,
        token_type_hint: token_type_hint
      }) do
    with {:ok, %Client{id: id}} <-
           Authorization.Client.authorize(
             id: client_id,
             source: client_source,
             grant_type: "revoke"
           ) do
      value
      |> find_token(token_type_hint)
      |> revoke_token(id, value)
    end
  end

  defp find_token(value, "refresh_token") do
    with nil <- Backplane.Oauth.AccessTokensAdapter.get_by(refresh_token: value) do
      Backplane.Oauth.AccessTokensAdapter.get_by(value: value)
    end
  end

  defp find_token(value, _token_type_hint) do
    with nil <- Backplane.Oauth.AccessTokensAdapter.get_by(value: value) do
      Backplane.Oauth.AccessTokensAdapter.get_by(refresh_token: value)
    end
  end

  defp revoke_token(%Token{client: %Client{id: id}, refresh_token: value} = token, id, value) do
    with {:ok, _token} <- AccessTokensAdapter.revoke_refresh_family(token), do: :ok
  end

  defp revoke_token(%Token{client: %Client{id: id}} = token, id, _value) do
    with {:ok, _token} <- AccessTokensAdapter.revoke(token) do
      :ok
    end
  end

  # Unknown tokens and tokens belonging to other clients are indistinguishable.
  defp revoke_token(_token, _id, _value), do: :ok
end
