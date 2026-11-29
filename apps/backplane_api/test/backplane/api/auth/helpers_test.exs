defmodule Backplane.Api.Auth.HelpersTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test, only: [conn: 2]

  alias Backplane.Api.Auth.Helpers

  test "uses the form-decoded Basic client and secret for preflight" do
    secret = "test: +% café"
    encoded = "configured-client:" <> URI.encode_www_form(secret)
    conn = put_req_header(conn(:post, "/oauth/token"), "authorization", basic(encoded))

    assert {:ok, "configured-client", ^secret} = Helpers.client_credentials(conn, %{})
  end

  test "rejects malformed Basic headers even when the form supplies credentials" do
    params = %{"client_id" => "configured-client", "client_secret" => "body-secret"}

    for header <- ["Basic invalid-base64", basic("configured-client:%FF")] do
      conn = put_req_header(conn(:post, "/oauth/token"), "authorization", header)
      assert {:error, :invalid_client} = Helpers.client_credentials(conn, params)
    end

    assert {:ok, "configured-client", "body-secret"} =
             Helpers.client_credentials(conn(:post, "/oauth/token"), params)
  end

  defp basic(value), do: "Basic " <> Base.encode64(value)
end
