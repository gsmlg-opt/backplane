defmodule Backplane.Api.Auth.BrowserBinding do
  @moduledoc false
  import Plug.Conn

  def ensure(conn) do
    case get_session(conn, :auth_browser_binding) do
      value when is_binary(value) ->
        {conn, value}

      nil ->
        value = Backplane.Auth.Transactions.random()
        {put_session(conn, :auth_browser_binding, value), value}
    end
  end
end
