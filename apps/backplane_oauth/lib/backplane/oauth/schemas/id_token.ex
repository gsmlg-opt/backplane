defmodule Backplane.Oauth.IdToken do
  @moduledoc """
  OpenID Connect id token schema and utilities
  """

  import Backplane.Oauth.Config, only: [issuer: 0]

  alias Backplane.Oauth
  alias Backplane.Oauth.Client
  alias Backplane.Oauth.ResourceOwner

  @type claims :: %{
          String.t() => String.t() | claims()
        }

  @type tokens :: %{
          optional(:code) => %Oauth.Token{
            sub: String.t(),
            client: Oauth.Client.t(),
            inserted_at: DateTime.t(),
            scope: String.t()
          },
          optional(:token) => %Oauth.Token{
            sub: String.t(),
            client: Oauth.Client.t(),
            inserted_at: DateTime.t(),
            scope: String.t()
          },
          optional(:base_token) => %Oauth.Token{
            sub: String.t(),
            client: Oauth.Client.t(),
            inserted_at: DateTime.t(),
            scope: String.t()
          }
        }

  @spec generate(tokens :: tokens(), nonce :: String.t() | nil) ::
          Oauth.Token.t() | {:error, :id_token_signing_failed}
  def generate(tokens, nonce) do
    {base_token, payload} = payload(tokens, nonce, %{})

    case Client.Crypto.id_token_sign(payload, base_token.client) do
      value when is_binary(value) -> %{base_token | type: "id_token", value: value}
      {:error, _reason} -> {:error, :id_token_signing_failed}
    end
  end

  defp payload(%{code: code} = tokens, nonce, acc) do
    tokens
    |> Map.put(:base_token, code)
    |> Map.delete(:code)
    |> payload(nonce, Map.put(acc, "c_hash", Client.Crypto.hash(code.value, code.client)))
  end

  defp payload(%{token: token} = tokens, nonce, acc) do
    tokens
    |> Map.put(:base_token, token)
    |> Map.delete(:token)
    |> payload(nonce, Map.put(acc, "at_hash", Client.Crypto.hash(token.value, token.client)))
  end

  defp payload(%{base_token: base_token}, nonce, acc) do
    {base_token, Map.merge(acc, payload(base_token, nonce))}
  end

  defp payload(
         %Oauth.Token{
           sub: sub,
           client: client,
           inserted_at: inserted_at,
           scope: scope,
           resource_owner: resource_owner,
           authenticated_at: authenticated_at,
           authentication_methods: authentication_methods
         },
         nonce
       ) do
    iat = DateTime.to_unix(inserted_at)

    ResourceOwner.claims(resource_owner, scope)
    |> Map.put("sub", sub)
    |> Map.put("iss", issuer())
    |> Map.put("aud", Client.protocol_id(client))
    |> Map.put("iat", iat)
    |> Map.put("exp", iat + client.id_token_ttl)
    |> put_claim("auth_time", unix(authenticated_at || resource_owner.authenticated_at))
    |> put_claim("amr", authentication_methods || resource_owner.authentication_methods)
    |> put_claim("nonce", nonce)
  end

  defp unix(nil), do: nil
  defp unix(time), do: DateTime.to_unix(time)

  defp put_claim(claims, key, value) when value in [nil, []], do: Map.delete(claims, key)
  defp put_claim(claims, key, value), do: Map.put(claims, key, value)
end
