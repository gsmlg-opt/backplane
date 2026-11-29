defmodule Backplane.Auth.CIMD.Fetch do
  @moduledoc false

  import Bitwise

  alias Backplane.Auth.CIMD.Document
  alias Backplane.HTTPClient

  @dns_timeout_ms 750
  @request_timeout_ms 3_000
  @max_body_bytes 16_384

  def get(id, uri, options) do
    resolver = Keyword.get(options, :resolver, &resolve/1)

    with {:ok, addresses} <- resolver.(uri.host),
         {:ok, address} <- approved_address(addresses),
         {:ok, %{status: 200, headers: headers, body: body}} <-
           HTTPClient.get(id,
             connect_address: address,
             redirect: false,
             retry: false,
             http1_reuse: false,
             max_body_bytes: @max_body_bytes,
             receive_timeout: @request_timeout_ms,
             headers: [{"accept", "application/json"}, {"accept-encoding", "identity"}],
             raw: true,
             adapter: Keyword.get(options, :adapter)
           ),
         true <- json_type?(headers),
         {:ok, document} <- Formata.JSON.decode(body),
         {:ok, metadata} <- Document.parse(id, document) do
      {:ok, metadata, Document.cache_ttl(headers)}
    else
      _failure -> {:error, :metadata_unavailable}
    end
  end

  defp json_type?(%{"content-type" => [value]}) do
    type = value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

    type == "application/json" or
      (String.starts_with?(type, "application/") and String.ends_with?(type, "+json"))
  end

  defp json_type?(_headers), do: false

  defp resolve(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, address} ->
        {:ok, [address]}

      {:error, _not_literal} ->
        {:ok, lookup(host, :inet) ++ lookup(host, :inet6)}
    end
  end

  defp lookup(host, family) do
    case :inet.getaddrs(String.to_charlist(host), family, @dns_timeout_ms) do
      {:ok, addresses} -> addresses
      {:error, _reason} -> []
    end
  end

  defp approved_address(addresses) do
    case Enum.find(addresses, &public_address?/1) do
      nil -> {:error, :no_public_address}
      address -> {:ok, address}
    end
  end

  defp public_address?({a, b, c, _}) do
    cond do
      a in [0, 10, 127] or a >= 224 -> false
      a == 100 and b in 64..127 -> false
      a == 169 and b == 254 -> false
      a == 172 and b in 16..31 -> false
      a == 192 and (b == 168 or {b, c} in [{0, 0}, {0, 2}, {88, 99}]) -> false
      a == 198 and (b in [18, 19] or {b, c} == {51, 100}) -> false
      a == 203 and {b, c} == {0, 113} -> false
      true -> true
    end
  end

  defp public_address?({a, b, _, _, _, _, _, _}) do
    band(a, 0xE000) == 0x2000 and a not in [0x2002, 0x3FFF] and
      not (a == 0x2001 and (b < 0x0200 or b == 0x0DB8))
  end

  defp public_address?(_), do: false
end
