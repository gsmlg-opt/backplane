defmodule Backplane.Api.Auth.BrowserSession do
  @moduledoc false

  import Plug.Conn

  alias Backplane.Auth.Accounts
  alias Backplane.Auth.Schemas.User

  def current(conn) do
    with token when is_binary(token) <- get_session(conn, :auth_session_token),
         {:ok, session} <- Accounts.get_session_by_token(token),
         %User{active: true} = user <- Accounts.get_user(session.user_id) do
      {:ok, session, user}
    else
      _invalid -> {:error, :login_required}
    end
  end

  def establish(conn, token) do
    conn
    |> configure_session(renew: true)
    |> delete_session(:pending_oauth_authorize)
    |> delete_session(:pending_oauth_client_id)
    |> put_session(:auth_session_token, token)
  end

  def revoke(conn) do
    case current(conn) do
      {:ok, session, user} -> Accounts.revoke_session(session, user)
      {:error, :login_required} -> :ok
    end
  end

  def attrs(conn) do
    %{
      user_agent: conn |> get_req_header("user-agent") |> List.first(),
      ip: :inet.ntoa(conn.remote_ip) |> to_string(),
      previous_token: get_session(conn, :auth_session_token)
    }
  end
end
