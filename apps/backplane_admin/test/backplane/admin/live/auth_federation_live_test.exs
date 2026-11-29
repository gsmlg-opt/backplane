defmodule Backplane.Admin.AuthFederationLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Accounts
  alias Backplane.Admin.Audit
  alias Backplane.Settings.Credentials
  alias Backplane.Settings.Credentials.Vault

  @path "/auth/federation"
  @secret "test-secret-never-rendered"
  @credential "sign-in-provider-test-credential"

  setup do
    {:ok, credential} = Credentials.store(@credential, @secret, "service")
    Vault.put(credential)
    on_exit(fn -> Vault.remove(@credential) end)
  end

  test "creates and toggles a provider with encrypted credentials and operator audit", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, @path)
    render_click(view, "add", %{})
    assert has_element?(view, "#sign-in-provider-form")
    refute has_element?(view, "[name='provider[enabled]']")

    html =
      render_submit(view, "save", %{
        "provider" => %{
          "slug" => "github",
          "client_id" => "fixture-app",
          "credential_name" => @credential,
          "enabled" => "false"
        }
      })

    assert html =~ "Configured"
    assert html =~ "/login/providers/github/callback"
    refute html =~ @secret
    provider = Accounts.get_auth_provider_by_slug("github")
    assert provider.enabled
    assert provider.metadata["credential_name"] == @credential
    refute provider.encrypted_client_secret =~ @secret
    assert {:ok, @secret} = Accounts.fetch_auth_provider_secret(provider)

    assert [%{actor: "trusted_operator"}] =
             Audit.list(%{action: "auth_provider.created", target_id: provider.id})

    assert render_click(view, "toggle", %{"id" => provider.id}) =~ "Disabled"
    refute Accounts.get_auth_provider_by_slug("github").enabled

    assert render_click(view, "edit", %{"id" => provider.id}) =~ "fixture-app"
    refute render(view) =~ @secret
  end

  test "invalid key keeps the form open with no echoed credential", %{conn: conn} do
    {:ok, view, _html} = live(conn, @path)
    render_click(view, "add", %{})

    html =
      render_submit(view, "save", %{
        "provider" => %{
          "slug" => "apple",
          "client_id" => "fixture-apple",
          "team_id" => "TEAMTEST00",
          "key_id" => "KEYTEST000",
          "credential_name" => @credential
        }
      })

    assert has_element?(view, "#sign-in-provider-form")
    assert has_element?(view, "#provider-error")
    refute html =~ @secret
    refute Accounts.get_auth_provider_by_slug("apple")
  end
end
