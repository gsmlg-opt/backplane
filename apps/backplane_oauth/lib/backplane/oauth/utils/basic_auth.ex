defmodule Backplane.Oauth.BasicAuth do
  @moduledoc """
  Decodes OAuth client credentials carried by HTTP Basic authentication.

  OAuth form-encodes each credential before building the Basic header.
  """

  @doc """
  Decode given authorization header and returns an array containing username and password.

  ## Examples
      iex> Backplane.Oauth.BasicAuth.decode("Basic dXNlcm5hbWU6cGFzc3dvcmQ=")
      {:ok, ["username", "password"]}

      iex> Backplane.Oauth.BasicAuth.decode("bad_authorization_header")
      {:error, "Invalid Basic authorization credentials."}

  """
  @spec decode(authorization_header :: String.t()) ::
          {:ok, list(String.t())} | {:error, String.t()}
  def decode(authorization_header) when is_binary(authorization_header) do
    with [scheme, encoded] <- String.split(authorization_header, " ", parts: 2),
         "basic" <- String.downcase(scheme, :ascii),
         {:ok, decoded} <- Base.decode64(encoded),
         [raw_username, raw_password] <- String.split(decoded, ":", parts: 2),
         username = URI.decode_www_form(raw_username),
         password = URI.decode_www_form(raw_password),
         true <- username != "" and text?(username) and text?(password) do
      {:ok, [username, password]}
    else
      _ -> {:error, "Invalid Basic authorization credentials."}
    end
  end

  defp text?(value), do: String.valid?(value) and not String.contains?(value, <<0>>)
end
