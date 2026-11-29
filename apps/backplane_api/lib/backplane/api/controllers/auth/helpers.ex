defmodule Backplane.Api.Auth.Helpers do
  @moduledoc false

  import Plug.Conn
  import Phoenix.Controller

  alias Backplane.Auth
  alias Backplane.Oauth.BasicAuth
  alias Backplane.Oauth.Ecto.Client

  def json_error(conn, status, error, description \\ nil) do
    body =
      %{error: error}
      |> maybe_put(:error_description, description)

    conn
    |> put_status(status)
    |> json(body)
  end

  def bearer_token(conn) do
    conn
    |> get_req_header("authorization")
    |> case do
      ["Bearer " <> token] when token != "" -> {:ok, token}
      _headers -> {:error, :invalid_token}
    end
  end

  @doc """
  Requires an enabled client before passing a credential-bearing request
  to the OAuth protocol implementation.
  """
  def check_client_enabled(conn, params) do
    with {:ok, client_id, _secret} <- client_credentials(conn, params),
         %Client{} <- Auth.OAuth.resolve_protocol_client(client_id) do
      :ok
    else
      _ -> {:error, :invalid_client}
    end
  end

  @doc "Extracts client credentials from HTTP basic auth or request params."
  def client_credentials(conn, params) do
    case get_req_header(conn, "authorization") do
      [] ->
        client_id = params["client_id"] || params[:client_id]
        secret = params["client_secret"] || params[:client_secret]

        if is_binary(client_id) and client_id != "" do
          {:ok, client_id, secret}
        else
          {:error, :invalid_client}
        end

      [header] ->
        case BasicAuth.decode(header) do
          {:ok, [client_id, secret]} -> {:ok, client_id, secret}
          {:error, _} -> {:error, :invalid_client}
        end

      _ ->
        {:error, :invalid_client}
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
