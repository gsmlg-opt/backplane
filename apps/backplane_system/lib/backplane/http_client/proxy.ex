defmodule Backplane.HTTPClient.Proxy do
  @moduledoc "Builds HTTP Fetch connection options for explicit proxy URLs."

  @type t :: {:http | :https, String.t(), :inet.port_number(), keyword()}

  @doc "Converts a proxy URL into HTTP Fetch connection options."
  @spec from_url(String.t() | nil) :: t() | nil
  def from_url(nil), do: nil

  def from_url(proxy_url) do
    uri = URI.parse(proxy_url)
    scheme = proxy_scheme(uri.scheme)

    cond do
      is_nil(scheme) or is_nil(uri.host) ->
        nil

      is_binary(uri.userinfo) and uri.userinfo != "" ->
        auth = {"proxy-authorization", "Basic " <> Base.encode64(uri.userinfo)}
        {scheme, uri.host, uri.port || default_proxy_port(scheme), [headers: [auth]]}

      true ->
        {scheme, uri.host, uri.port || default_proxy_port(scheme), []}
    end
  end

  defp proxy_scheme("http"), do: :http
  defp proxy_scheme("https"), do: :https
  defp proxy_scheme(_), do: nil

  defp default_proxy_port(:http), do: 80
  defp default_proxy_port(:https), do: 443
end
