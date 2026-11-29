defmodule Backplane.Auth.CIMD.Document do
  @moduledoc false

  @max_identifier_bytes 1_024
  @allowed_grants ["authorization_code", "refresh_token"]

  def client_uri(id) when is_binary(id) and byte_size(id) <= @max_identifier_bytes do
    with {:ok, %URI{scheme: "https", host: host, path: "/" <> rest, port: port} = uri} <-
           URI.new(id),
         true <- is_binary(host) and host != "" and port in 1..65_535,
         true <- uri.userinfo == nil and uri.fragment == nil and uri.query == nil,
         true <- rest != "" and not dot_segments?(rest) do
      {:ok, uri}
    else
      _invalid -> {:error, :invalid_identifier}
    end
  end

  def client_uri(_), do: {:error, :invalid_identifier}

  defp dot_segments?(path) do
    Enum.any?(String.split(path, "/"), fn part -> URI.decode(part) in [".", ".."] end)
  end

  def parse(id, %{"client_id" => id, "client_name" => name, "redirect_uris" => uris} = document)
      when is_binary(name) and byte_size(name) in 1..120 and is_list(uris) do
    with true <- String.trim(name) != "" and not Regex.match?(~r/[[:cntrl:]]/, name),
         true <- length(uris) in 1..16 and Enum.all?(uris, &valid_redirect?/1),
         :ok <- authenticate_with_none(document),
         {:ok, grants} <- grants(document),
         true <- code_response?(document) do
      {:ok, %{name: name, redirect_uris: uris |> Enum.uniq() |> Enum.sort(), grants: grants}}
    else
      _invalid -> {:error, :invalid_document}
    end
  end

  def parse(_, _), do: {:error, :invalid_document}

  defp valid_redirect?(redirect) when is_binary(redirect) and byte_size(redirect) <= 255 do
    case URI.new(redirect) do
      {:ok, %URI{scheme: scheme, host: host, port: port, userinfo: nil, fragment: nil}}
      when is_binary(host) and host != "" and port in 1..65_535 ->
        not String.contains?(redirect, ["*", "\\"]) and
          (scheme == "https" or
             (scheme == "http" and host in ["127.0.0.1", "::1", "localhost"]))

      _invalid ->
        false
    end
  end

  defp valid_redirect?(_), do: false

  defp authenticate_with_none(document) do
    method = document["token_endpoint_auth_method"]
    supported = document["token_endpoint_auth_methods_supported"]

    credentials_present? =
      Enum.any?(["client_secret", "client_secret_expires_at"], &Map.has_key?(document, &1))

    cond do
      credentials_present? ->
        :error

      is_nil(supported) and method in [nil, "none"] ->
        :ok

      is_list(supported) and "none" in supported and
        Enum.all?(supported, &(&1 in ["none", "private_key_jwt"])) and
          (is_nil(method) or method in supported) ->
        :ok

      true ->
        :error
    end
  end

  defp grants(document) do
    case Map.get(document, "grant_types", ["authorization_code"]) do
      grants when is_list(grants) ->
        if "authorization_code" in grants do
          {:ok, Enum.filter(@allowed_grants, &(&1 in grants))}
        else
          :error
        end

      _invalid ->
        :error
    end
  end

  defp code_response?(document) do
    case Map.get(document, "response_types", ["code"]) do
      types when is_list(types) -> "code" in types
      _invalid -> false
    end
  end

  def cache_ttl(headers) do
    directives =
      headers
      |> Map.get("cache-control", [])
      |> Enum.flat_map(&String.split(String.downcase(&1), ","))
      |> Enum.map(&String.trim/1)

    if Enum.any?(directives, &(&1 in ["no-store", "no-cache", "private"])) do
      0
    else
      directives
      |> Enum.find_value(300, fn
        "max-age=" <> seconds ->
          case Integer.parse(String.trim(seconds, "\"")) do
            {number, ""} when number >= 0 -> min(number, 900)
            _invalid -> nil
          end

        _directive ->
          nil
      end)
      |> subtract_age(headers)
    end
  end

  defp subtract_age(ttl, headers) do
    case Map.get(headers, "age", []) do
      [age] ->
        case Integer.parse(age) do
          {seconds, ""} when seconds >= 0 -> max(ttl - seconds, 0)
          _ignored -> ttl
        end

      _ages ->
        ttl
    end
  end
end
