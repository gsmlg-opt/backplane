defmodule Backplane.Accounts.ProviderCredentials do
  @moduledoc "Local sign-in prerequisites and client credentials for supported identity providers."

  alias Backplane.Accounts.AuthProvider
  alias Backplane.Settings.Encryption

  @github "https://github.com"
  @google "https://accounts.google.com"
  @apple "https://appleid.apple.com"

  def prepare(%AuthProvider{enabled: true, client_id: id} = provider)
      when is_binary(id) and id != "" do
    with {:ok, issuer} <- configured_issuer(provider),
         {:ok, secret} when byte_size(secret) > 0 <-
           Encryption.decrypt(provider.encrypted_client_secret) do
      client_secret(provider, issuer, secret)
    else
      _ -> {:error, :provider_unavailable}
    end
  end

  def prepare(_provider), do: {:error, :provider_unavailable}

  def usable_identity?(%AuthProvider{} = provider, issuer, email) do
    with {:ok, ^issuer} <- configured_issuer(provider),
         true <- email_allowed?(provider, email),
         {:ok, _credential} <- prepare(provider) do
      true
    else
      _ -> false
    end
  end

  def email_allowed?(%AuthProvider{allowed_email_domains: domains}, email) do
    case domains do
      values when values in [nil, []] ->
        true

      allowed when is_binary(email) ->
        case String.split(String.downcase(email), "@") do
          [_local, domain] -> Enum.any?(allowed, &(String.downcase(String.trim(&1)) == domain))
          _ -> false
        end

      _ ->
        false
    end
  end

  defp configured_issuer(%AuthProvider{slug: "github", kind: "oauth2", issuer: issuer})
       when issuer in [nil, @github],
       do: {:ok, @github}

  defp configured_issuer(%AuthProvider{slug: "google", kind: "oidc", issuer: @google}),
    do: {:ok, @google}

  defp configured_issuer(%AuthProvider{slug: "apple", kind: "oidc", issuer: @apple}),
    do: {:ok, @apple}

  defp configured_issuer(_provider), do: {:error, :provider_unavailable}

  defp client_secret(
         %{metadata: %{"team_id" => team, "key_id" => kid}, client_id: id},
         @apple,
         pem
       )
       when is_binary(team) and team != "" and is_binary(kid) and kid != "" do
    now = System.system_time(:second)
    jwk = JOSE.JWK.from_pem(pem)

    {_meta, secret} =
      jwk
      |> JOSE.JWT.sign(
        %{"alg" => "ES256", "kid" => kid},
        %{"iss" => team, "sub" => id, "aud" => @apple, "iat" => now, "exp" => now + 300}
      )
      |> JOSE.JWS.compact()

    {:ok, secret}
  rescue
    _ -> {:error, :provider_unavailable}
  end

  defp client_secret(_provider, @apple, _pem), do: {:error, :provider_unavailable}
  defp client_secret(_provider, _issuer, secret), do: {:ok, secret}
end
