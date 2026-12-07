defmodule Backplane.Admin.OAuthCallbackController do
  @moduledoc """
  Handles the OAuth 2.0 authorization-code callback for Anthropic, OpenAI, Google, and Figma.

  After the user authenticates in their browser the provider redirects to
  GET /oauth/callback?code=…&state=… which this controller handles.
  """

  use Backplane.Admin, :controller

  require Logger

  alias Backplane.Admin.FigmaOAuth
  alias Backplane.Settings.{Credentials, OAuthRefresher, OAuthStateStore}

  @anthropic_token_url "https://platform.claude.com/v1/oauth/token"
  @openai_token_url "https://auth0.openai.com/oauth/token"

  @anthropic_client_id "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
  @openai_client_id "app_EMoamEEZ73f0CkXaXp7hrann"
  @google_token_url "https://oauth2.googleapis.com/token"
  @request_timeout_ms 30_000

  def callback(conn, %{"code" => code, "state" => state}) do
    case OAuthStateStore.pop(state) do
      {:ok,
       %{
         "vendor" => vendor,
         "cred_name" => cred_name,
         "code_verifier" => _,
         "redirect_uri" => _
       } = attrs} ->
        result = complete_callback(code, Map.put(attrs, "oauth_state", state))

        case result do
          {:ok, _credential} ->
            conn
            |> put_flash(
              :info,
              dgettext("user", "Connected %{vendor} as '%{name}'",
                vendor: vendor_label(vendor),
                name: cred_name
              )
            )
            |> redirect(to: ~p"/system/credentials")

          {:credential_store_error, reason} ->
            Logger.warning("OAuth credential store failed: #{inspect(reason)}")

            conn
            |> put_flash(
              :error,
              dgettext("errors", "Auth succeeded but failed to save credential")
            )
            |> redirect(to: ~p"/system/credentials")

          {:error, reason} ->
            Logger.warning("OAuth code exchange failed: #{inspect(reason)}")

            conn
            |> put_flash(
              :error,
              dgettext("errors", "Authorization failed: %{reason}",
                reason: format_error(vendor, reason)
              )
            )
            |> redirect(to: ~p"/system/credentials")
        end

      :error ->
        conn
        |> put_flash(:error, "OAuth state expired or invalid. Please try again.")
        |> redirect(to: ~p"/system/credentials")
    end
  end

  def callback(conn, %{"error" => error, "error_description" => desc}) do
    conn
    |> put_flash(
      :error,
      dgettext("errors", "Authorization denied: %{description} (%{error})",
        description: desc,
        error: error
      )
    )
    |> redirect(to: ~p"/system/credentials")
  end

  def callback(conn, %{"error" => error}) do
    conn
    |> put_flash(:error, dgettext("errors", "Authorization denied: %{error}", error: error))
    |> redirect(to: ~p"/system/credentials")
  end

  def callback(conn, _params) do
    conn
    |> put_flash(:error, dgettext("errors", "Invalid OAuth callback — missing code or state"))
    |> redirect(to: ~p"/system/credentials")
  end

  # ── Private helpers ─────────────────────────────────────────────────────────

  defp complete_callback(code, %{"vendor" => "figma_oauth"} = attrs),
    do: FigmaOAuth.complete_popped(code, attrs)

  defp complete_callback(code, attrs) do
    vendor = attrs["vendor"]

    with {:ok, proxy_opts} <- Credentials.oauth_proxy_options(attrs["outbound_proxy_id"]),
         {:ok, tokens, hints} <-
           exchange_code(
             vendor,
             code,
             attrs["code_verifier"],
             attrs["redirect_uri"],
             attrs,
             proxy_opts
           ) do
      case Credentials.store_device_token(
             attrs["cred_name"],
             vendor,
             tokens,
             hints,
             OAuthStateStore.credential_options(attrs)
           ) do
        {:ok, credential} ->
          Backplane.Admin.Audit.record("credential.oauth_connect", "credential", credential.id)
          {:ok, credential}

        {:error, reason} ->
          {:credential_store_error, reason}
      end
    end
  end

  defp exchange_code("anthropic_oauth", code, code_verifier, redirect_uri, attrs, proxy_opts) do
    body = %{
      "grant_type" => "authorization_code",
      "code" => code,
      "state" => attrs["oauth_state"],
      "redirect_uri" => redirect_uri,
      "client_id" => @anthropic_client_id,
      "code_verifier" => code_verifier
    }

    case post_token(@anthropic_token_url, proxy_opts,
           json: body,
           headers: OAuthRefresher.anthropic_oauth_token_headers(),
           receive_timeout: @request_timeout_ms
         ) do
      {:ok, %{status: 200, body: resp}} ->
        access = resp["access_token"] || resp["api_key"]
        refresh = resp["refresh_token"] || ""
        expires_in = resp["expires_in"] || 3600
        expires_at = System.system_time(:millisecond) + expires_in * 1_000

        tokens = %{access_token: access, refresh_token: refresh, expires_at: expires_at}
        hints = build_anthropic_hints(resp)
        {:ok, tokens, hints}

      {:ok, %{status: status, body: body}} ->
        {:error, {:http, status, body}}

      {:error, reason} ->
        {:error, {:transport, reason}}
    end
  end

  defp exchange_code("openai_oauth", code, code_verifier, redirect_uri, _attrs, proxy_opts) do
    body = %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => redirect_uri,
      "client_id" => @openai_client_id,
      "code_verifier" => code_verifier
    }

    case post_token(@openai_token_url, proxy_opts,
           form: body,
           receive_timeout: @request_timeout_ms
         ) do
      {:ok, %{status: 200, body: resp}} ->
        access = resp["access_token"]
        refresh = resp["refresh_token"] || ""
        expires_in = resp["expires_in"] || 3600
        expires_at = System.system_time(:millisecond) + expires_in * 1_000

        tokens = %{access_token: access, refresh_token: refresh, expires_at: expires_at}
        hints = build_openai_hints(resp)
        {:ok, tokens, hints}

      {:ok, %{status: status, body: body}} ->
        {:error, {:http, status, body}}

      {:error, reason} ->
        {:error, {:transport, reason}}
    end
  end

  defp exchange_code("google_oauth", code, code_verifier, redirect_uri, _attrs, proxy_opts) do
    with {:ok, client_id, client_secret} <- google_client_credentials() do
      body =
        %{
          "grant_type" => "authorization_code",
          "code" => code,
          "redirect_uri" => redirect_uri,
          "client_id" => client_id,
          "code_verifier" => code_verifier
        }
        |> maybe_put("client_secret", client_secret)

      case post_token(google_token_url(), proxy_opts,
             form: body,
             receive_timeout: @request_timeout_ms
           ) do
        {:ok, %{status: 200, body: resp}} ->
          access = resp["access_token"]
          refresh = resp["refresh_token"] || ""
          expires_in = resp["expires_in"] || 3600
          expires_at = System.system_time(:millisecond) + expires_in * 1_000

          tokens = %{access_token: access, refresh_token: refresh, expires_at: expires_at}
          hints = build_google_hints(resp)
          {:ok, tokens, hints}

        {:ok, %{status: status, body: body}} ->
          {:error, {:http, status, body}}

        {:error, reason} ->
          {:error, {:transport, reason}}
      end
    end
  end

  defp exchange_code(vendor, _code, _code_verifier, _redirect_uri, _attrs, _proxy_opts) do
    {:error, {:unsupported_vendor, vendor}}
  end

  defp post_token(url, proxy_opts, opts) do
    Backplane.HTTPClient.post(url, Keyword.merge(proxy_opts, opts))
  end

  defp build_anthropic_hints(resp) do
    %{}
    |> maybe_put("subscription_type", resp["subscription_type"] || resp["plan"])
    |> maybe_put("organization_uuid", resp["organization_uuid"] || resp["org_id"])
  end

  defp build_openai_hints(resp) do
    %{}
    |> maybe_put("account_id", resp["account_id"])
  end

  defp build_google_hints(resp) do
    %{"auth_mode" => "antigravity"}
    |> maybe_put(
      "email",
      get_in(resp, ["id_token"]) && decode_email_from_id_token(resp["id_token"])
    )
  end

  defp decode_email_from_id_token(nil), do: nil

  defp decode_email_from_id_token(id_token) do
    with [_, payload_b64 | _] <- String.split(id_token, "."),
         {:ok, payload_json} <- Base.url_decode64(payload_b64, padding: false),
         {:ok, payload} <- Formata.JSON.decode(payload_json) do
      payload["email"]
    else
      _ -> nil
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp google_client_credentials do
    client_id =
      google_oauth_value(
        :google_client_id,
        "GOOGLE_OAUTH_CLIENT_ID",
        OAuthRefresher.google_antigravity_client_id()
      )

    client_secret =
      google_oauth_value(
        :google_client_secret,
        "GOOGLE_OAUTH_CLIENT_SECRET",
        default_google_client_secret(client_id)
      )

    if client_id,
      do: {:ok, client_id, client_secret},
      else: {:error, :missing_google_oauth_client_id}
  end

  defp google_token_url do
    google_oauth_value(:google_token_url, nil, @google_token_url)
  end

  defp default_google_client_secret(client_id) do
    if client_id == OAuthRefresher.google_antigravity_client_id() do
      OAuthRefresher.google_antigravity_client_secret()
    end
  end

  defp google_oauth_value(key, env_key, default) do
    [
      :backplane
      |> Application.get_env(Backplane.Settings.OAuthRefresher, [])
      |> Keyword.get(key),
      env_key && System.get_env(env_key),
      default
    ]
    |> Enum.find_value(&normalize_optional_string/1)
  end

  defp normalize_optional_string(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  defp normalize_optional_string(_), do: nil

  defp vendor_label("anthropic_oauth"), do: "Claude Plan"
  defp vendor_label("openai_oauth"), do: "OpenAI Codex"
  defp vendor_label("google_oauth"), do: "Google Antigravity"
  defp vendor_label("figma_oauth"), do: "Figma MCP"
  defp vendor_label(v), do: v

  defp format_error("figma_oauth", reason), do: FigmaOAuth.format_error(reason)

  defp format_error(_vendor, {:http, status, %{"error_description" => desc}}),
    do: dgettext("errors", "%{description} (%{status})", description: desc, status: status)

  defp format_error(
         _vendor,
         {:http, status, %{"error" => %{"message" => message, "type" => type}}}
       ),
       do:
         dgettext("errors", "%{message} (%{type}, %{status})",
           message: message,
           type: type,
           status: status
         )

  defp format_error(_vendor, {:http, status, %{"error" => %{"message" => message}}}),
    do: dgettext("errors", "%{message} (%{status})", message: message, status: status)

  defp format_error(_vendor, {:http, status, %{"error" => err}}),
    do: dgettext("errors", "%{error} (%{status})", error: err, status: status)

  defp format_error(_vendor, {:http, status, _}),
    do: dgettext("errors", "HTTP %{status}", status: status)

  defp format_error(_vendor, other), do: inspect(other)
end
