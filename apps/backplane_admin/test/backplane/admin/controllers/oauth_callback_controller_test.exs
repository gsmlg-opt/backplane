defmodule Backplane.Admin.OAuthCallbackControllerTest do
  use Backplane.Admin.LiveCase, async: false

  import ExUnit.CaptureLog

  alias Backplane.Admin.FigmaOAuth
  alias Backplane.Repo
  alias Backplane.Settings.{Credential, Credentials, OAuthRefresher, OAuthStateStore}

  @redirect_uri "http://localhost:4003/oauth/callback"

  setup do
    OAuthStateStore.clear()

    {:ok, pid} = Gaoxy.HTTP.start_link(plug: {__MODULE__.FigmaTokenEndpoint, []}, port: 0)
    %{local: {:ok, {_ip, port}}} = Gaoxy.info(pid, :http)
    previous = Application.get_env(:backplane, OAuthRefresher, [])

    Application.put_env(
      :backplane,
      OAuthRefresher,
      Keyword.merge(previous,
        figma_token_url: "http://localhost:#{port}/figma/token",
        figma_mcp_client_id: "figma client",
        figma_mcp_client_secret: "secret:with/slash"
      )
    )

    on_exit(fn ->
      OAuthStateStore.clear()
      Application.put_env(:backplane, OAuthRefresher, previous)

      try do
        Gaoxy.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    {:ok, port: port}
  end

  test "exchanges a Figma code with Basic auth and stores an upstream credential", %{conn: conn} do
    state = put_figma_state("shared-figma")

    conn = get(conn, "/oauth/callback", %{"code" => "valid-code", "state" => state})

    assert redirected_to(conn) == "/system/credentials"

    credential = Repo.get_by!(Credential, name: "shared-figma")
    assert credential.kind == "upstream"
    assert credential.metadata == %{"auth_type" => "figma_oauth"}
    assert {:ok, "figma-access-token"} = Credentials.fetch("shared-figma")
  end

  test "Figma and Google use the proxy from saved authorization state", %{port: port} do
    proxy =
      Repo.insert!(%Backplane.OutboundProxies{name: "login", url: "http://127.0.0.1:#{port}"})

    options = Application.get_env(:backplane, OAuthRefresher)

    Application.put_env(
      :backplane,
      OAuthRefresher,
      Keyword.merge(options,
        figma_token_url: "http://127.0.0.1:1/figma/token",
        google_token_url: "http://127.0.0.1:1/google/token"
      )
    )

    for {vendor, token} <- [
          {"figma_oauth", "figma-access-token"},
          {"google_oauth", "google-access-token"}
        ] do
      name = "callback-proxy-#{vendor}"

      state =
        OAuthStateStore.put(%{
          "vendor" => vendor,
          "cred_name" => name,
          "code_verifier" => "test-code-verifier",
          "redirect_uri" => @redirect_uri,
          "outbound_proxy_id" => proxy.id
        })

      conn =
        get(build_conn(), "/oauth/callback", %{
          "code" => "valid-code",
          "state" => state,
          "outbound_proxy_id" => ""
        })

      assert redirected_to(conn) == "/system/credentials"
      assert Repo.get_by!(Credential, name: name).outbound_proxy_id == proxy.id
      assert {:ok, ^token} = Credentials.fetch(name)
    end
  end

  test "uses the dynamically registered identity and stores it only in the encrypted blob", %{
    conn: conn
  } do
    oauth_client = %{
      "client_id" => "dynamic-client",
      "client_secret" => "dynamic-secret",
      "token_endpoint_auth_method" => "client_secret_basic"
    }

    state = put_figma_state("dynamic-figma", oauth_client, true)
    conn = get(conn, "/oauth/callback", %{"code" => "dynamic-code", "state" => state})

    assert redirected_to(conn) == "/system/credentials"
    credential = Repo.get_by!(Credential, name: "dynamic-figma")
    assert credential.metadata == %{"auth_type" => "figma_oauth"}

    {:ok, plaintext} = Backplane.Settings.Encryption.decrypt(credential.encrypted_value)
    assert Formata.JSON.decode!(plaintext)["oauth_client"] == oauth_client
  end

  test "exchanges a Figma code as a public client" do
    oauth_client = %{
      "client_id" => "public-client",
      "token_endpoint_auth_method" => "none"
    }

    state = put_figma_state("public-figma", oauth_client, true)
    response = get(build_conn(), "/oauth/callback", %{"code" => "public-code", "state" => state})

    assert redirected_to(response) == "/system/credentials"
    assert {:ok, "public-access-token"} = Credentials.fetch("public-figma")
  end

  test "exchanges a Figma code with client_secret_post" do
    oauth_client = %{
      "client_id" => "post-client",
      "client_secret" => "post-secret",
      "token_endpoint_auth_method" => "client_secret_post"
    }

    state = put_figma_state("post-figma", oauth_client, true)
    response = get(build_conn(), "/oauth/callback", %{"code" => "post-code", "state" => state})

    assert redirected_to(response) == "/system/credentials"
    assert {:ok, "post-access-token"} = Credentials.fetch("post-figma")
  end

  test "manual callback validates the redirect URI and consumes state" do
    state = put_figma_state("wrong-redirect")

    assert {:error, :figma_callback_redirect_mismatch} =
             FigmaOAuth.complete_callback_url(
               "http://attacker.invalid/oauth/callback?code=valid-code&state=#{state}"
             )

    assert :error = OAuthStateStore.pop(state)
  end

  test "manual provider denial consumes state without creating a credential" do
    state = put_figma_state("denied-figma")

    assert {:error, {:provider_error, "access_denied", "The owner cancelled"}} =
             FigmaOAuth.complete_callback_url(
               @redirect_uri <>
                 "?" <>
                 URI.encode_query(%{
                   "error" => "access_denied",
                   "error_description" => "The owner cancelled",
                   "state" => state
                 })
             )

    assert :error = OAuthStateStore.pop(state)
    refute Repo.get_by(Credential, name: "denied-figma")
  end

  test "rejects incomplete successful responses without replacing the usable token", %{
    conn: _conn
  } do
    assert {:ok, _} = store_existing("shared-figma")

    for code <- ["missing-refresh", "zero-expiry", "blank-access"] do
      state = put_figma_state("shared-figma")
      response = get(build_conn(), "/oauth/callback", %{"code" => code, "state" => state})

      assert redirected_to(response) == "/system/credentials"
      assert {:ok, "existing-access-token"} = Credentials.fetch("shared-figma")
    end
  end

  test "consumes callback state exactly once", %{conn: conn} do
    state = put_figma_state("shared-figma")

    first = get(conn, "/oauth/callback", %{"code" => "valid-code", "state" => state})
    assert redirected_to(first) == "/system/credentials"

    replay = get(build_conn(), "/oauth/callback", %{"code" => "valid-code", "state" => state})
    assert redirected_to(replay) == "/system/credentials"
    assert Phoenix.Flash.get(replay.assigns.flash, :error) =~ "state expired or invalid"
  end

  test "rejects an unknown state without calling the token endpoint", %{conn: conn} do
    response =
      get(conn, "/oauth/callback", %{
        "code" => "valid-code",
        "state" => "not-a-stored-state"
      })

    assert redirected_to(response) == "/system/credentials"
    assert Phoenix.Flash.get(response.assigns.flash, :error) =~ "state expired or invalid"
    refute Repo.get_by(Credential, name: "shared-figma")
  end

  test "reports provider denial without creating a credential", %{conn: conn} do
    response =
      get(conn, "/oauth/callback", %{
        "error" => "access_denied",
        "error_description" => "The owner cancelled authorization"
      })

    assert redirected_to(response) == "/system/credentials"
    assert Phoenix.Flash.get(response.assigns.flash, :error) =~ "owner cancelled"
    refute Repo.get_by(Credential, name: "shared-figma")
  end

  test "does not expose unrelated provider response fields or the client secret", %{conn: conn} do
    state = put_figma_state("shared-figma")

    log =
      capture_log(fn ->
        response =
          get(conn, "/oauth/callback", %{"code" => "rejected-code", "state" => state})

        assert redirected_to(response) == "/system/credentials"
        flash = Phoenix.Flash.get(response.assigns.flash, :error)
        assert flash =~ "expired authorization code"
        refute flash =~ "provider-access-token"
        refute flash =~ "provider-client-secret"
      end)

    refute log =~ "provider-access-token"
    refute log =~ "provider-client-secret"
    refute log =~ "secret:with/slash"
  end

  defp put_figma_state(name, oauth_client \\ nil, persist_oauth_client? \\ false) do
    attrs = %{
      "vendor" => "figma_oauth",
      "cred_name" => name,
      "code_verifier" => "test-code-verifier",
      "redirect_uri" => @redirect_uri
    }

    attrs =
      if oauth_client do
        attrs
        |> Map.put("oauth_client", oauth_client)
        |> Map.put("persist_oauth_client", persist_oauth_client?)
      else
        attrs
      end

    OAuthStateStore.put(attrs)
  end

  defp store_existing(name) do
    Credentials.store_oauth_token(
      name,
      "figma_oauth",
      %{
        access_token: "existing-access-token",
        refresh_token: "existing-refresh-token",
        expires_at: System.system_time(:millisecond) + 3_600_000
      },
      "upstream",
      %{}
    )
  end
end

defmodule Backplane.Admin.OAuthCallbackControllerTest.FigmaTokenEndpoint do
  use Plug.Router

  @redirect_uri "http://localhost:4003/oauth/callback"

  plug(:match)
  plug(Plug.Parsers, parsers: [:urlencoded], pass: ["*/*"])
  plug(:dispatch)

  post "/google/token" do
    json(conn, 200, %{
      "access_token" => "google-access-token",
      "refresh_token" => "google-refresh",
      "expires_in" => 3600
    })
  end

  post "/figma/token" do
    configured_auth = "Basic " <> Base.encode64("figma+client:secret%3Awith%2Fslash")
    dynamic_auth = "Basic " <> Base.encode64("dynamic-client:dynamic-secret")

    valid_auth? =
      get_req_header(conn, "authorization") in [[configured_auth], [dynamic_auth]] or
        (get_req_header(conn, "authorization") == [] and
           ((conn.body_params["client_id"] == "public-client" and
               is_nil(conn.body_params["client_secret"])) or
              (conn.body_params["client_id"] == "post-client" and
                 conn.body_params["client_secret"] == "post-secret")))

    valid_request? =
      valid_auth? and
        conn.body_params["grant_type"] == "authorization_code" and
        conn.body_params["redirect_uri"] == @redirect_uri and
        conn.body_params["code_verifier"] == "test-code-verifier" and
        conn.body_params["resource"] == "https://mcp.figma.com/mcp"

    cond do
      not valid_request? ->
        json(conn, 400, %{"error" => "invalid_request"})

      conn.body_params["code"] == "valid-code" ->
        json(conn, 200, %{
          "access_token" => "figma-access-token",
          "refresh_token" => "figma-refresh-token",
          "expires_in" => 3600,
          "token_type" => "Bearer"
        })

      conn.body_params["code"] == "dynamic-code" ->
        json(conn, 200, %{
          "access_token" => "dynamic-access-token",
          "refresh_token" => "dynamic-refresh-token",
          "expires_in" => 3600
        })

      conn.body_params["code"] == "public-code" ->
        json(conn, 200, %{
          "access_token" => "public-access-token",
          "refresh_token" => "public-refresh-token",
          "expires_in" => 3600
        })

      conn.body_params["code"] == "post-code" ->
        json(conn, 200, %{
          "access_token" => "post-access-token",
          "refresh_token" => "post-refresh-token",
          "expires_in" => 3600
        })

      conn.body_params["code"] == "missing-refresh" ->
        json(conn, 200, %{"access_token" => "replacement-access", "expires_in" => 3600})

      conn.body_params["code"] == "zero-expiry" ->
        json(conn, 200, %{
          "access_token" => "replacement-access",
          "refresh_token" => "replacement-refresh",
          "expires_in" => 0
        })

      conn.body_params["code"] == "blank-access" ->
        json(conn, 200, %{
          "access_token" => " ",
          "refresh_token" => "replacement-refresh",
          "expires_in" => 3600
        })

      conn.body_params["code"] == "rejected-code" ->
        json(conn, 401, %{
          "error" => "invalid_grant",
          "error_description" => "expired authorization code",
          "access_token" => "provider-access-token",
          "client_secret" => "provider-client-secret"
        })

      true ->
        json(conn, 400, %{"error" => "unknown_code"})
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Formata.JSON.encode!(body))
  end
end
