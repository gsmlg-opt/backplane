defmodule Backplane.Oauth.BasicAuthTest do
  use ExUnit.Case, async: true

  alias Backplane.Oauth.BasicAuth

  test "form-decodes both fields before authenticating an OAuth Basic request" do
    client_id = "native client: % and +"
    secret = "two: words, 100% + café"
    encoded = Enum.map_join([client_id, secret], ":", &URI.encode_www_form/1)

    assert {:ok, [^client_id, ^secret]} = BasicAuth.decode(header(encoded))
  end

  test "accepts generated credentials and splits only at the first delimiter" do
    assert {:ok, ["legacy-id", "legacy_secret-42"]} =
             BasicAuth.decode(header("legacy-id:legacy_secret-42"))

    assert {:ok, ["opaque-app", "raw:secret"]} =
             BasicAuth.decode(header("opaque-app:raw:secret"))
  end

  test "rejects malformed credentials without returning header contents" do
    for input <- [
          "Bearer sentinel",
          "Basic not-base64",
          header("no-delimiter"),
          header(":missing-id"),
          header("client:%FF"),
          header("client:%00")
        ] do
      assert {:error, "Invalid Basic authorization credentials."} = BasicAuth.decode(input)
    end
  end

  defp header(credential), do: "Basic " <> Base.encode64(credential)
end
