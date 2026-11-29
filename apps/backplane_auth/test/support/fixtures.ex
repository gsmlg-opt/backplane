defmodule Backplane.Auth.Fixtures do
  @moduledoc "Test fixtures for Backplane Auth domain records."

  alias Backplane.Auth

  def auth_user_fixture!(attrs \\ []) do
    password = Keyword.get(attrs, :password, "correct horse battery staple")

    attrs =
      attrs
      |> Keyword.drop([:password])
      |> Keyword.put_new(:email, "user-#{unique()}@example.com")
      |> Keyword.put_new(:name, "Test User")
      |> Map.new()

    {:ok, user} = Auth.Accounts.create_user(attrs)
    {:ok, _credential} = Auth.Accounts.set_password(user, password)

    user
  end

  def oauth_client_fixture!(attrs \\ []) do
    attrs =
      attrs
      |> Keyword.put_new(:name, "Test OAuth Client")
      |> Keyword.put_new(:redirect_uris, ["https://client.example.test/oauth/callback"])
      |> Keyword.put_new(:scopes, ["openid", "profile", "email"])
      |> Keyword.put_new(:confidential, true)
      |> Keyword.put_new(:pkce, true)
      |> Map.new()

    oauth_module = Module.concat(Auth, OAuth)

    case apply(oauth_module, :create_client, [attrs]) do
      {:ok, %{client: client, secret: secret}} ->
        client_with_secret(client, secret)

      {:ok, client} ->
        client
    end
  end

  @doc """
  Issues an access token (with refresh token) through Boruta's adapter, the
  same path the token endpoint uses. Returns the `Backplane.Oauth.Ecto.Token` row;
  the JWT access token is its `value`.
  """
  def access_token_fixture!(user, client, scopes) when is_list(scopes) do
    oauth_client =
      client.id
      |> Auth.OAuth.get_client()
      |> Backplane.Oauth.Ecto.OauthMapper.to_oauth_schema()

    {:ok, token} =
      Backplane.Oauth.Ecto.AccessTokens.create(
        %{client: oauth_client, sub: user.id, scope: Enum.join(scopes, " ")},
        refresh_token: true
      )

    row = Backplane.Repo.get_by!(Backplane.Oauth.Ecto.Token, value: token.value)
    authorize_fixture!(row, user, client, scopes, nil)
  end

  @doc """
  Issues a resource-bound access token through authorization-code lineage.

  The code is bound before Boruta generates the access-token JWT so the signer
  can resolve the canonical resource audience from `previous_code`.
  """
  def resource_access_token_fixture!(user, client, scopes, resource) when is_list(scopes) do
    code_value = "fixture-code-#{unique()}"

    code =
      Backplane.Repo.insert!(%Backplane.Oauth.Ecto.Token{
        type: "code",
        value: code_value,
        client_id: client.id,
        sub: user.id,
        scope: Enum.join(scopes, " "),
        expires_at: System.system_time(:second) + 60
      })

    {:ok, _binding} =
      Auth.TokenResources.bind_issued("code", client.id, code.value, resource)

    oauth_client =
      client.id
      |> Auth.OAuth.get_client()
      |> Backplane.Oauth.Ecto.OauthMapper.to_oauth_schema()

    {:ok, oauth_token} =
      Backplane.Oauth.Ecto.AccessTokens.create(
        %{
          client: oauth_client,
          sub: user.id,
          scope: Enum.join(scopes, " "),
          previous_code: code.value
        },
        refresh_token: true
      )

    {:ok, _binding} =
      Auth.TokenResources.bind_issued(
        "access_token",
        client.id,
        oauth_token.value,
        resource
      )

    row =
      Backplane.Repo.get_by!(Backplane.Oauth.Ecto.Token,
        type: "access_token",
        client_id: client.id,
        value: oauth_token.value
      )

    authorize_fixture!(row, user, client, scopes, resource)
  end

  defp authorize_fixture!(row, user, client, scopes, resource) do
    {:ok, _} =
      Backplane.Repo.transaction(fn ->
        role_name = "fixture-#{unique()}"
        {:ok, role} = Auth.RBAC.create_role(%{name: role_name, label: role_name})

        for scope <- scopes do
          Auth.OAuth.get_scope(scope) || Auth.OAuth.create_scope(%{name: scope})
          {:ok, _} = Auth.RBAC.assign_role_scope(role, scope)
        end

        {:ok, _} = Auth.RBAC.assign_user_role(user, role)
        user = Auth.Accounts.get_user(user.id)
        grant = Auth.Grants.allow!(user, client, resource, Enum.join(scopes, " "))
        {:ok, _} = Auth.Grants.snapshot(row.id, grant, user)
      end)

    row
  end

  defp client_with_secret(client, secret) when is_map(client) do
    client
    |> struct_to_map()
    |> Map.put(:plaintext_secret, secret)
  end

  defp struct_to_map(%{__struct__: _} = struct), do: Map.from_struct(struct)
  defp struct_to_map(map), do: map

  defp unique, do: System.unique_integer([:positive])
end
