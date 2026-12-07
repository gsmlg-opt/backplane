defmodule Backplane.Auth.Federation.Provider do
  @moduledoc "OAuth and OpenID Connect adapters for the supported sign-in providers."

  alias Backplane.Accounts.{AuthProvider, ProviderCredentials}
  alias Backplane.HTTPClient
  alias Backplane.HTTPClient.Response

  @google "https://accounts.google.com"
  @apple "https://appleid.apple.com"
  @github "https://github.com"
  @google_token "https://oauth2.googleapis.com/token"
  @google_jwks "https://www.googleapis.com/oauth2/v3/certs"

  defdelegate prepare(provider), to: ProviderCredentials
  defdelegate email_allowed?(provider, email), to: ProviderCredentials

  def authorization_url(provider, redirect, state, nonce, verifier) do
    params = %{
      "client_id" => provider.client_id,
      "redirect_uri" => redirect,
      "response_type" => "code",
      "state" => state
    }

    {endpoint, provider_params} =
      case provider.slug do
        "github" ->
          {@github <> "/login/oauth/authorize",
           Map.merge(pkce_parameters(verifier), %{"scope" => "read:user user:email"})}

        "google" ->
          {@google <> "/o/oauth2/v2/auth",
           Map.merge(pkce_parameters(verifier), %{
             "scope" => "openid email profile",
             "nonce" => nonce
           })}

        "apple" ->
          {@apple <> "/auth/authorize",
           %{"scope" => "name email", "response_mode" => "form_post", "nonce" => nonce}}
      end

    endpoint <> "?" <> URI.encode_query(Map.merge(params, provider_params))
  end

  def exchange(provider, code, redirect, nonce, verifier, callback_user) do
    with {:ok, proxy} <- Backplane.OutboundProxies.resolve(provider),
         {:ok, secret} <- prepare(provider),
         {:ok, token_url, jwks_url} <- protocol_urls(provider.slug, proxy),
         {:ok, token} <-
           request(:post, token_url,
             proxy: proxy,
             form: token_form(provider, code, redirect, secret, verifier)
           ),
         {:ok, identity} <- identity(provider, token, jwks_url, nonce, callback_user, proxy) do
      {:ok, identity}
    else
      _ -> {:error, :provider_exchange_failed}
    end
  end

  defp protocol_urls("github", _proxy), do: {:ok, @github <> "/login/oauth/access_token", nil}
  defp protocol_urls("apple", _proxy), do: {:ok, @apple <> "/auth/token", @apple <> "/auth/keys"}

  defp protocol_urls("google", proxy) do
    case request(:get, @google <> "/.well-known/openid-configuration", proxy: proxy) do
      {:ok, %{"issuer" => @google, "token_endpoint" => @google_token, "jwks_uri" => @google_jwks}} ->
        {:ok, @google_token, @google_jwks}

      _ ->
        {:error, :invalid_discovery}
    end
  end

  defp token_form(provider, code, redirect, secret, verifier) do
    form = %{
      "grant_type" => "authorization_code",
      "client_id" => provider.client_id,
      "client_secret" => secret,
      "code" => code,
      "redirect_uri" => redirect
    }

    if provider.slug == "apple", do: form, else: Map.put(form, "code_verifier", verifier)
  end

  defp identity(%AuthProvider{slug: "github"}, %{"access_token" => token}, _, _, _, proxy)
       when is_binary(token) and token != "" do
    opts = [auth: {:bearer, token}, proxy: proxy]

    with {:ok, %{"id" => id} = profile} when is_integer(id) and id > 0 <-
           request(:get, "https://api.github.com/user", opts) do
      {:ok,
       %{
         issuer: @github,
         subject: Integer.to_string(id),
         name: bounded(profile["name"], 512),
         email: github_verified_email(opts),
         verification_source: "github_user_api"
       }}
    else
      _ -> {:error, :invalid_identity}
    end
  end

  defp identity(
         %AuthProvider{} = provider,
         %{"id_token" => jwt},
         jwks_url,
         nonce,
         callback_user,
         proxy
       )
       when is_binary(jwt) and is_binary(jwks_url) do
    with {:ok, %{"keys" => keys}} when is_list(keys) <- request(:get, jwks_url, proxy: proxy),
         {:ok, claims} <- verify_jwt(jwt, keys),
         :ok <- validate_claims(claims, provider, nonce) do
      {:ok,
       %{
         issuer: provider.issuer,
         subject: claims["sub"],
         email: verified_email(claims["email"], claims["email_verified"], provider.slug),
         name: bounded(claims["name"], 512) || apple_name(provider.slug, callback_user),
         verification_source: "oidc_id_token"
       }}
    end
  end

  defp identity(_provider, _token, _url, _nonce, _callback, _proxy),
    do: {:error, :invalid_identity}

  defp github_verified_email(opts) do
    case request(:get, "https://api.github.com/user/emails?per_page=100", opts) do
      {:ok, emails} when is_list(emails) ->
        Enum.find_value(emails, fn
          %{"email" => email, "primary" => true, "verified" => true} ->
            verified_email(email, true, "github")

          _ ->
            nil
        end)

      _ ->
        nil
    end
  end

  defp verify_jwt(jwt, keys) do
    with %JOSE.JWS{fields: %{"kid" => kid}} when is_binary(kid) <- JOSE.JWT.peek_protected(jwt),
         [key] <- Enum.filter(keys, &match?(%{"kid" => ^kid, "kty" => "RSA"}, &1)),
         {true, %JOSE.JWT{fields: claims}, _} <-
           JOSE.JWT.verify_strict(JOSE.JWK.from_map(key), ["RS256"], jwt) do
      {:ok, claims}
    else
      _ -> {:error, :invalid_identity}
    end
  rescue
    _ -> {:error, :invalid_identity}
  end

  defp validate_claims(
         %{
           "iss" => issuer,
           "aud" => audience,
           "exp" => exp,
           "iat" => iat,
           "nonce" => nonce,
           "sub" => sub
         } = claims,
         provider,
         nonce
       )
       when is_binary(sub) and byte_size(sub) in 1..512 and is_integer(exp) and is_integer(iat) do
    now = System.system_time(:second)

    if issuer_matches?(issuer, provider.issuer) and
         audience_matches?(audience, claims["azp"], provider.client_id) and
         exp > now and iat <= now + 60 and iat >= now - 600 do
      :ok
    else
      {:error, :invalid_identity}
    end
  end

  defp validate_claims(_claims, _provider, _nonce), do: {:error, :invalid_identity}

  defp issuer_matches?("accounts.google.com", @google), do: true
  defp issuer_matches?(issuer, expected), do: issuer == expected

  defp audience_matches?(id, azp, id) when azp in [nil, id], do: true
  defp audience_matches?([id], azp, id) when azp in [nil, id], do: true
  defp audience_matches?(audience, id, id) when is_list(audience), do: id in audience
  defp audience_matches?(_audience, _azp, _id), do: false

  defp verified_email(email, verified, slug)
       when verified == true or (verified == "true" and slug == "apple") do
    with normalized when is_binary(normalized) <- bounded(email, 320),
         true <- Regex.match?(~r/\A[^@\s]+@[^@\s]+\z/, normalized) do
      String.downcase(normalized)
    else
      _ -> nil
    end
  end

  defp verified_email(_email, _verified, _slug), do: nil

  defp apple_name("apple", value) when is_binary(value) and byte_size(value) <= 4_096 do
    case Formata.JSON.decode(value) do
      {:ok, %{"name" => name}} when is_map(name) ->
        [bounded(name["firstName"], 200), bounded(name["lastName"], 200)]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" ")
        |> bounded(512)

      _ ->
        nil
    end
  end

  defp apple_name(_slug, _value), do: nil

  defp bounded(value, max)
       when is_binary(value) and byte_size(value) > 0 and byte_size(value) <= max do
    case String.trim(value) do
      "" -> nil
      nonempty -> nonempty
    end
  end

  defp bounded(_value, _max), do: nil

  defp pkce_parameters(verifier) do
    %{
      "code_challenge" => :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false),
      "code_challenge_method" => "S256"
    }
  end

  defp request(method, url, opts) do
    opts =
      :backplane_auth
      |> Application.get_env(:federation_http_options, [])
      |> Keyword.merge(opts)
      |> Keyword.merge(
        method: method,
        url: url,
        redirect: false,
        retry: false,
        receive_timeout: 5_000,
        max_body_bytes: 131_072,
        headers: [{"accept", "application/json"}]
      )

    case HTTPClient.request(opts) do
      {:ok, %Response{status: status, body: body}} when status in 200..299 -> {:ok, body}
      _ -> {:error, :provider_unavailable}
    end
  end
end
