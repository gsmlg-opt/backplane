defmodule Backplane.Settings.OpenAICodexAuthTest do
  use BackplaneSystem.DataCase, async: false

  alias Backplane.OutboundProxies
  alias Backplane.Settings.{Credential, Credentials, Encryption, OpenAICodexAuth, TokenCache}

  setup do
    TokenCache.clear()

    {:ok, pid} = Gaoxy.HTTP.start_link(plug: {__MODULE__.MockEndpoint, []}, port: 0)
    %{local: {:ok, {_ip, port}}} = Gaoxy.info(pid, :http)

    prior_codex = Application.get_env(:backplane, OpenAICodexAuth, [])
    prior_refresher = Application.get_env(:backplane, Backplane.Settings.OAuthRefresher, [])

    Application.put_env(:backplane, OpenAICodexAuth,
      device_user_code_url: "http://localhost:#{port}/api/accounts/deviceauth/usercode",
      device_token_url: "http://localhost:#{port}/api/accounts/deviceauth/token",
      token_url: "http://localhost:#{port}/oauth/token",
      revoke_url: "http://localhost:#{port}/oauth/revoke"
    )

    Application.put_env(:backplane, Backplane.Settings.OAuthRefresher,
      openai_token_url: "http://localhost:#{port}/oauth/token"
    )

    on_exit(fn ->
      Application.put_env(:backplane, OpenAICodexAuth, prior_codex)
      Application.put_env(:backplane, Backplane.Settings.OAuthRefresher, prior_refresher)

      try do
        Gaoxy.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    {:ok, mock_port: port}
  end

  defmodule MockEndpoint do
    use Plug.Router

    plug(:match)
    plug(Plug.Parsers, parsers: [:urlencoded, :json], pass: ["*/*"], json_decoder: Formata.JSON)
    plug(:dispatch)

    post "/api/accounts/deviceauth/usercode" do
      if conn.body_params["client_id"] == "app_EMoamEEZ73f0CkXaXp7hrann" do
        resp = %{
          "device_auth_id" => "mock-device-auth-id",
          "usercode" => "LNKB-13LTY",
          "interval" => "1"
        }

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Formata.JSON.encode!(resp))
      else
        send_resp(conn, 400, "bad client")
      end
    end

    post "/api/accounts/deviceauth/token" do
      case conn.body_params do
        %{"device_auth_id" => "pending-device-auth-id"} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(403, Formata.JSON.encode!(%{"error" => "authorization_pending"}))

        %{"device_auth_id" => "mock-device-auth-id", "user_code" => "LNKB-13LTY"} ->
          resp = %{
            "authorization_code" => "mock-authorization-code",
            "code_challenge" => "mock-code-challenge",
            "code_verifier" => "mock-code-verifier"
          }

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Formata.JSON.encode!(resp))

        _ ->
          send_resp(conn, 400, "bad poll")
      end
    end

    post "/oauth/token" do
      case conn.body_params["grant_type"] do
        "authorization_code" ->
          resp = %{
            "id_token" =>
              jwt(%{
                "chatgpt_account_id" => "acc-123",
                "chatgpt_plan_type" => "plus",
                "email" => "codex@example.com",
                "organization_id" => "org-123",
                "project_id" => "proj-123",
                "exp" => 1_900_000_000
              }),
            "access_token" => "access-from-code",
            "refresh_token" => "refresh-from-code"
          }

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Formata.JSON.encode!(resp))

        "refresh_token" ->
          resp = %{
            "id_token" =>
              jwt(%{
                "chatgpt_account_id" => "acc-456",
                "chatgpt_plan_type" => "team",
                "email" => "fresh@example.com",
                "exp" => 1_900_000_000
              }),
            "access_token" => "access-from-refresh",
            "refresh_token" => "refresh-from-refresh",
            "expires_in" => 3600
          }

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Formata.JSON.encode!(resp))

        _ ->
          send_resp(conn, 400, "bad grant")
      end
    end

    post "/oauth/revoke" do
      if conn.body_params["token_type_hint"] == "refresh_token" do
        send_resp(conn, 200, "{}")
      else
        send_resp(conn, 400, "bad revoke")
      end
    end

    defp jwt(payload) do
      encoded_payload = payload |> Formata.JSON.encode!() |> Base.url_encode64(padding: false)
      "header.#{encoded_payload}.sig"
    end
  end

  describe "start_device_login/0" do
    test "requests a Codex device code" do
      assert {:ok, login} = OpenAICodexAuth.start_device_login()

      assert login.device_auth_id == "mock-device-auth-id"
      assert login.user_code == "LNKB-13LTY"
      assert login.interval_seconds == 1
      assert login.verification_url == "https://auth.openai.com/codex/device"
      assert login.status == :pending
      assert login.expires_at > System.system_time(:millisecond)
    end

    test "uses an explicitly configured proxy for device-code requests", %{
      mock_port: port
    } do
      Application.put_env(:backplane, OpenAICodexAuth,
        device_user_code_url: "http://auth.openai.invalid/api/accounts/deviceauth/usercode",
        http_options: [proxy: {:http, "127.0.0.1", port, []}]
      )

      assert {:ok, login} = OpenAICodexAuth.start_device_login()
      assert login.device_auth_id == "mock-device-auth-id"
    end
  end

  test "device login carries its proxy through polling, exchange, refresh and revocation", %{
    mock_port: port
  } do
    {:ok, proxy} =
      OutboundProxies.save(%OutboundProxies{}, %{name: "codex", url: "http://127.0.0.1:#{port}"})

    Application.put_env(:backplane, OpenAICodexAuth,
      device_user_code_url: "http://codex-origin.invalid/api/accounts/deviceauth/usercode",
      device_token_url: "http://codex-origin.invalid/api/accounts/deviceauth/token",
      token_url: "http://codex-origin.invalid/oauth/token",
      revoke_url: "http://codex-origin.invalid/oauth/revoke",
      http_options: [proxy: {:http, "127.0.0.1", 1, []}]
    )

    name = "bound-codex"

    assert {:ok, login} =
             OpenAICodexAuth.start_device_login(
               credential_name: name,
               outbound_proxy_id: proxy.id
             )

    assert {:ok, code} = OpenAICodexAuth.poll_device_login(login)
    assert {:ok, %{credential_name: ^name}} = OpenAICodexAuth.exchange_authorization_code(code)
    assert Credentials.Vault.get(name).outbound_proxy_id == proxy.id

    tokens = %{credential_name: name, refresh_token: "refresh-from-code"}
    assert {:ok, %{account_id: "acc-456"}} = OpenAICodexAuth.refresh_tokens(tokens)
    assert :ok = OpenAICodexAuth.revoke_tokens(tokens)
  end

  test "a deleted proxy ends an in-progress device login before contacting the reachable origin",
       %{
         mock_port: port
       } do
    {:ok, proxy} =
      OutboundProxies.save(%OutboundProxies{}, %{name: "pending", url: "http://127.0.0.1:#{port}"})

    assert {:ok, login} = OpenAICodexAuth.start_device_login(outbound_proxy_id: proxy.id)
    assert {:ok, _} = OutboundProxies.delete(proxy)

    assert {:error, {:transport_error, :outbound_proxy_unavailable}} =
             OpenAICodexAuth.poll_device_login(login)
  end

  describe "poll_device_login/1" do
    test "returns pending for an incomplete login" do
      login = %{
        device_auth_id: "pending-device-auth-id",
        user_code: "LNKB-13LTY",
        interval_seconds: 1,
        expires_at: System.system_time(:millisecond) + 60_000
      }

      assert {:pending, ^login} = OpenAICodexAuth.poll_device_login(login)
    end

    test "returns authorization-code exchange material when login completes" do
      login = %{
        device_auth_id: "mock-device-auth-id",
        user_code: "LNKB-13LTY",
        interval_seconds: 1,
        expires_at: System.system_time(:millisecond) + 60_000
      }

      assert {:ok,
              %{
                authorization_code: "mock-authorization-code",
                code_challenge: "mock-code-challenge",
                code_verifier: "mock-code-verifier"
              }} = OpenAICodexAuth.poll_device_login(login)
    end
  end

  describe "exchange_authorization_code/1" do
    test "exchanges the code, decodes metadata, and stores encrypted tokens" do
      code_result = %{
        authorization_code: "mock-authorization-code",
        code_challenge: "mock-code-challenge",
        code_verifier: "mock-code-verifier",
        credential_name: "codex-device"
      }

      assert {:ok,
              %{
                status: :authenticated,
                credential_name: "codex-device",
                account_id: "acc-123",
                plan_type: "plus",
                email: "codex@example.com"
              }} = OpenAICodexAuth.exchange_authorization_code(code_result)

      cred = Repo.get_by!(Credential, name: "codex-device")
      assert cred.metadata["auth_type"] == "openai_oauth"
      assert cred.metadata["auth_mode"] == "chatgpt"
      assert cred.metadata["account_id"] == "acc-123"
      assert cred.metadata["plan_type"] == "plus"

      assert {:ok, raw} = Encryption.decrypt(cred.encrypted_value)
      stored = Formata.JSON.decode!(raw)
      assert stored["type"] == "codex_device_oauth"
      assert stored["auth_mode"] == "chatgpt"
      assert stored["access_token"] == "access-from-code"
      assert stored["refresh_token"] == "refresh-from-code"
      assert stored["account_id"] == "acc-123"
      assert stored["expires_at"] == 1_900_000_000_000
      assert is_binary(stored["last_refresh"])

      assert {:ok, "access-from-code"} = Credentials.fetch("codex-device")
    end
  end

  describe "refresh_tokens/1" do
    test "refreshes rotating tokens and persists the new token set" do
      token_set = %{
        "credential_name" => "codex-refresh",
        "type" => "codex_device_oauth",
        "auth_mode" => "chatgpt",
        "id_token" => "old-id",
        "access_token" => "old-access",
        "refresh_token" => "old-refresh",
        "expires_at" => System.system_time(:millisecond) - 1000
      }

      assert {:ok,
              %{
                status: :authenticated,
                credential_name: "codex-refresh",
                account_id: "acc-456",
                plan_type: "team",
                email: "fresh@example.com"
              }} = OpenAICodexAuth.refresh_tokens(token_set)

      cred = Repo.get_by!(Credential, name: "codex-refresh")
      assert {:ok, raw} = Encryption.decrypt(cred.encrypted_value)
      stored = Formata.JSON.decode!(raw)
      assert stored["access_token"] == "access-from-refresh"
      assert stored["refresh_token"] == "refresh-from-refresh"
      assert stored["id_token"] != "old-id"
      assert is_binary(stored["last_refresh"])
    end
  end

  describe "read_token_state/0 and logout/0" do
    test "reads and logs out the default Codex credential" do
      expires_at = System.system_time(:millisecond) + 60 * 60 * 1000

      {:ok, _} =
        Credentials.store_device_token(
          "openai-codex",
          "openai_oauth",
          %{
            "type" => "codex_device_oauth",
            "auth_mode" => "chatgpt",
            "id_token" => "id",
            "access_token" => "access-live",
            "refresh_token" => "refresh-live",
            "expires_at" => expires_at,
            "account_id" => "acc-live",
            "plan_type" => "plus"
          },
          %{"account_id" => "acc-live", "plan_type" => "plus"}
        )

      assert {:ok,
              %{
                status: :authenticated,
                credential_name: "openai-codex",
                account_id: "acc-live",
                plan_type: "plus",
                expires_at: ^expires_at
              }} = OpenAICodexAuth.read_token_state()

      assert {:ok, %{status: :logged_out}} = OpenAICodexAuth.logout()
      assert {:error, :not_found} = Credentials.fetch("openai-codex")
    end
  end
end
