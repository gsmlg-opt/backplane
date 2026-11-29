defmodule Backplane.Oauth.ConfigTest do
  use ExUnit.Case, async: false

  alias Backplane.Oauth.{Cache, Client, Config, Scope, Token}
  alias Backplane.Oauth.Ecto.{ClientStore, ScopeStore, TokenStore}

  test "reads Backplane.Oauth configuration from the :backplane_oauth application" do
    assert Config.issuer() == Application.fetch_env!(:backplane_oauth, Backplane.Oauth)[:issuer]
    assert Config.repo() == Backplane.Repo
  end

  test "the forked application is the :backplane_oauth OTP application" do
    assert Application.get_application(Backplane.Oauth.Config) == :backplane_oauth
    assert Application.get_application(Backplane.Oauth.Cache) == :backplane_oauth
  end

  test "standalone defaults preserve cached clients and static protocol identifiers" do
    previous = Application.fetch_env!(:backplane_oauth, Backplane.Oauth)
    on_exit(fn -> Application.put_env(:backplane_oauth, Backplane.Oauth, previous) end)

    defaults = Keyword.drop(previous, [:cache_credentials, :require_s256_pkce])
    Application.put_env(:backplane_oauth, Backplane.Oauth, defaults)
    assert Config.cache_credentials?()
    refute Config.require_s256_pkce?()

    if Supervisor.which_children(Backplane.Oauth.Supervisor) == [] do
      start_supervised!(Cache)
    end

    client = %Client{id: Ecto.UUID.generate(), access_token_ttl: 60}
    assert Client.protocol_id(client) == client.id
    assert {:ok, ^client} = ClientStore.put(client)
    assert {:ok, ^client} = ClientStore.get_client(client.id)

    token = %Token{
      type: "access_token",
      client: client,
      value: "synthetic-standalone-test-access",
      refresh_token: "synthetic-standalone-test-refresh"
    }

    assert {:ok, ^token} = TokenStore.put(token)
    assert {:ok, ^token} = TokenStore.get(value: token.value)
    assert {:ok, ^token} = TokenStore.get(refresh_token: token.refresh_token)
    assert {:ok, ^token} = TokenStore.invalidate(token)
    assert {:error, "Not cached."} = TokenStore.get(value: token.value)
    assert {:error, "Not cached."} = TokenStore.get(refresh_token: token.refresh_token)
    assert :ok = ClientStore.invalidate(client)
    assert {:error, "Client not cached."} = ClientStore.get_client(client.id)

    scopes = [%Scope{name: "synthetic.scope"}]
    assert ^scopes = ScopeStore.put_public(scopes)
    assert {:ok, ^scopes} = ScopeStore.get(:public)
    assert :ok = ScopeStore.invalidate(:all)
    assert {:error, "Scopes not cached."} = ScopeStore.get(:public)
  end

  test "outbound fetches require configured trusted hosts or authorities" do
    previous = Application.get_env(:backplane_oauth, Backplane.Oauth)
    on_exit(fn -> Application.put_env(:backplane_oauth, Backplane.Oauth, previous) end)

    Application.put_env(
      :backplane_oauth,
      Backplane.Oauth,
      Keyword.put(previous, :issuer, "not a url")
    )

    assert {:error, "Client must configure trusted hosts or authorities for outbound requests."} =
             Backplane.Oauth.HttpClient.get("https://example.invalid/jwks")

    assert {:error, "Host is not trusted for outbound requests."} =
             Backplane.Oauth.HttpClient.get("https://example.invalid/jwks", "", [
               "trusted.invalid"
             ])
  end
end
