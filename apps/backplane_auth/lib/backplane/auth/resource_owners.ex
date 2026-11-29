defmodule Backplane.Auth.ResourceOwners do
  @moduledoc "Boruta resource-owner adapter backed by Backplane Auth users."

  @behaviour Backplane.Oauth.ResourceOwners

  alias Backplane.Auth.{Accounts, OAuth}
  alias Backplane.Auth.Schemas.User
  alias Backplane.Oauth.Ecto.OauthMapper
  alias Backplane.Oauth.ResourceOwner

  @impl true
  def get_by(sub: sub) when is_binary(sub) do
    sub
    |> Accounts.get_user()
    |> to_result()
  end

  @impl true
  def get_by(username: _username), do: {:error, "username lookup is not supported"}

  @impl true
  def check_password(%ResourceOwner{}, _password) do
    {:error, "password grant is not supported"}
  end

  @impl true
  def authorized_scopes(%ResourceOwner{sub: sub}) do
    case Accounts.get_user(sub) do
      %User{active: true} -> Enum.map(OAuth.list_scopes(), &OauthMapper.to_oauth_schema/1)
      _ -> []
    end
  end

  @impl true
  def claims(%ResourceOwner{extra_claims: claims}, scope) do
    allowed = String.split(scope || "")

    fields =
      if("email" in allowed, do: ["email", "email_verified"], else: []) ++
        if "profile" in allowed, do: ["name"], else: []

    Map.take(claims || %{}, fields)
  end

  defp to_result(%User{active: true} = user), do: {:ok, from_user(user)}
  defp to_result(%User{}), do: {:error, "resource owner is inactive"}
  defp to_result(nil), do: {:error, "resource owner not found"}

  @doc "Builds the Boruta resource owner for an authenticated user."
  def from_user(%User{} = user) do
    %ResourceOwner{
      sub: user.id,
      username: user.email,
      last_login_at: user.last_login_at,
      extra_claims: %{
        "email" => user.email,
        "email_verified" => not is_nil(user.email_verified_at),
        "name" => user.name
      }
    }
  end
end
