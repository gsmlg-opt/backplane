defmodule Backplane.Api.Auth.RegistrationController do
  use Backplane.Api, :controller

  alias Backplane.Auth.{DynamicRegistration, RateLimit}

  def create(conn, _params) do
    conn =
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("pragma", "no-cache")

    with :ok <- require_json(conn),
         :ok <-
           RateLimit.take("client_registration", :inet.ntoa(conn.remote_ip) |> to_string(), 30),
         {:ok, client} <- DynamicRegistration.register(conn.body_params) do
      conn |> put_status(:created) |> json(client)
    else
      {:error, :unsupported_media_type} ->
        error(conn, :unsupported_media_type, "invalid_client_metadata")

      {:error, :rate_limited} ->
        error(conn, :too_many_requests, "temporarily_unavailable")

      {:error, :invalid_redirect_uri} ->
        error(conn, :bad_request, "invalid_redirect_uri")

      {:error, _reason} ->
        error(conn, :bad_request, "invalid_client_metadata")
    end
  end

  defp require_json(conn) do
    case get_req_header(conn, "content-type") do
      [type] ->
        case Plug.Conn.Utils.media_type(type) do
          {:ok, "application", "json", _} -> :ok
          _ -> {:error, :unsupported_media_type}
        end

      _ ->
        {:error, :unsupported_media_type}
    end
  end

  defp error(conn, status, code), do: conn |> put_status(status) |> json(%{error: code})
end
