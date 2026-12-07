defmodule Backplane.Settings.CredentialsOAuthTest do
  use BackplaneSystem.DataCase, async: false

  alias Backplane.OutboundProxies
  alias Backplane.Settings.{Credentials, TokenCache}

  defmodule TokenProxy do
    def init(opts), do: opts

    def call(%{method: "POST", request_path: "/token"} = conn, _opts) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"access_token":"tok-abc","expires_in":3600}))
    end
  end

  setup do
    TokenCache.clear()
    :ok
  end

  describe "store/4 OAuth2 validation" do
    test "rejects oauth2 without client_id" do
      meta = %{
        "auth_type" => "oauth2_client_credentials",
        "token_url" => "https://auth.example.com/token"
      }

      assert {:error, :missing_client_id} = Credentials.store("bad-oauth", "secret", "llm", meta)
    end

    test "rejects oauth2 without token_url" do
      meta = %{
        "auth_type" => "oauth2_client_credentials",
        "client_id" => "my-client"
      }

      assert {:error, :missing_token_url} = Credentials.store("bad-oauth2", "secret", "llm", meta)
    end

    test "rejects oauth2 with http:// token_url (non-localhost)" do
      meta = %{
        "auth_type" => "oauth2_client_credentials",
        "client_id" => "c",
        "token_url" => "http://auth.example.com/token"
      }

      assert {:error, :insecure_token_url} =
               Credentials.store("bad-oauth3", "secret", "llm", meta)
    end

    test "accepts oauth2 with http://localhost token_url" do
      meta = %{
        "auth_type" => "oauth2_client_credentials",
        "client_id" => "c",
        "token_url" => "http://localhost:8080/token"
      }

      assert {:ok, _} = Credentials.store("local-oauth", "secret", "llm", meta)
    end

    test "creates oauth2 credential with valid metadata" do
      meta = %{
        "auth_type" => "oauth2_client_credentials",
        "client_id" => "my-client",
        "token_url" => "https://auth.example.com/token",
        "scope" => "read write"
      }

      assert {:ok, cred} = Credentials.store("my-oauth", "client-secret", "llm", meta)
      assert cred.metadata["auth_type"] == "oauth2_client_credentials"
      assert cred.metadata["client_id"] == "my-client"
    end

    test "non-oauth2 credentials pass validation" do
      assert {:ok, _} = Credentials.store("plain-key", "sk-123", "llm")
      assert {:ok, _} = Credentials.store("with-meta", "sk-456", "llm", %{"some" => "data"})
    end
  end

  describe "rotate/2 token cache invalidation" do
    test "invalidates token cache for oauth2 credential" do
      meta = %{
        "auth_type" => "oauth2_client_credentials",
        "client_id" => "c",
        "token_url" => "http://localhost:9999/token"
      }

      {:ok, _} = Credentials.store("rot-oauth", "old-secret", "llm", meta)

      # Manually put a token in cache
      TokenCache.put("rot-oauth", "cached-token", 3600)
      assert {:ok, "cached-token"} = TokenCache.get("rot-oauth")

      # Rotate
      {:ok, _} = Credentials.rotate("rot-oauth", "new-secret")

      # Cache should be invalidated
      assert :miss = TokenCache.get("rot-oauth")
    end
  end

  test "client credentials use the stored binding unless the resource explicitly selects a route" do
    {:ok, pid} = Gaoxy.HTTP.start_link(plug: {TokenProxy, []}, port: 0)

    %{local: {:ok, {_ip, port}}} = Gaoxy.info(pid, :http)

    try do
      meta = %{
        "auth_type" => "oauth2_client_credentials",
        "client_id" => "test-client",
        "token_url" => "http://localhost:1/token"
      }

      {:ok, proxy} =
        OutboundProxies.save(%OutboundProxies{}, %{
          name: "exchange",
          url: "http://127.0.0.1:#{port}"
        })

      assert {:ok, _} =
               Credentials.store("proxy-exchange", "valid-secret", "llm", meta,
                 outbound_proxy_id: proxy.id
               )

      assert {:ok, "tok-abc"} = Credentials.fetch("proxy-exchange")
      assert {:error, _} = OutboundProxies.delete(proxy)

      Credentials.invalidate_token("proxy-exchange")

      assert {:error, {:token_exchange_error, _}} =
               Credentials.fetch("proxy-exchange", proxy: nil)

      assert {:error, {:token_exchange_error, _}} =
               Credentials.fetch("proxy-exchange", proxy: {:http, "127.0.0.1", 1, []})

      assert {:ok, _} = Credentials.update("proxy-exchange", %{outbound_proxy_id: nil})

      assert {:ok, "tok-abc"} =
               Credentials.fetch("proxy-exchange", proxy: {:http, "127.0.0.1", port, []})

      assert {:ok, _} = OutboundProxies.delete(proxy)
    after
      Gaoxy.stop(pid)
    end
  end

  describe "delete/1 token cache invalidation" do
    test "invalidates token cache on delete" do
      {:ok, _} = Credentials.store("del-cache", "secret", "llm")
      TokenCache.put("del-cache", "cached-tok", 3600)

      :ok = Credentials.delete("del-cache")
      assert :miss = TokenCache.get("del-cache")
    end
  end

  describe "invalidate_token/1" do
    test "removes cached token" do
      TokenCache.put("inv-test", "tok", 3600)
      assert {:ok, "tok"} = TokenCache.get("inv-test")

      Credentials.invalidate_token("inv-test")
      assert :miss = TokenCache.get("inv-test")
    end
  end
end
