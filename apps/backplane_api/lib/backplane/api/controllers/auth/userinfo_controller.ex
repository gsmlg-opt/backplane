defmodule Backplane.Api.Auth.UserinfoController do
  use Backplane.Api, :controller

  alias Backplane.Api.Auth.Helpers
  alias Backplane.Auth

  def show(conn, _params) do
    with {:ok, token} <- Helpers.bearer_token(conn),
         {:ok, claims} <- Auth.Tokens.verify_access_token(token),
         :ok <- validate_openid_scope(claims),
         %{active: true} = user <- Auth.Accounts.get_user(claims["sub"]) do
      json(conn, userinfo_response(user, claims))
    else
      _invalid -> Helpers.json_error(conn, 401, "invalid_token")
    end
  end

  defp validate_openid_scope(claims) do
    if "openid" in scopes(claims), do: :ok, else: {:error, :invalid_token}
  end

  defp userinfo_response(user, claims) do
    user
    |> Auth.ResourceOwners.from_user()
    |> Auth.ResourceOwners.claims(claims["scope"])
    |> Map.put("sub", user.id)
  end

  defp scopes(%{"scope" => scope}) when is_binary(scope), do: String.split(scope, " ", trim: true)
  defp scopes(_claims), do: []
end
