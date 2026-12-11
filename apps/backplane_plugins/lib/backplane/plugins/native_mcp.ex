defmodule Backplane.Plugins.NativeMCP do
  @moduledoc false

  alias Backplane.PluginProtocol.MCP

  @remote ~w(sse streamable-http)
  @auth ~w(oauth oauth_resource scopes)

  def project(servers) do
    {projected, auth} =
      Enum.reduce(servers, {%{}, %{}}, fn {name, native}, {servers, auth} ->
        {config, requirement} = project_server(native)
        auth = if requirement, do: Map.put(auth, name, requirement), else: auth
        {Map.put(servers, name, config), auth}
      end)

    # Agent Plugins 1.0.0 reserves manifest extensions for host-specific metadata.
    # Credentials and native client registration stay in the original declaration.
    extensions =
      if map_size(auth) == 0,
        do: %{},
        else: %{"extensions" => %{"org.gsmlg.backplane" => %{"mcpOAuth" => auth}}}

    {projected, extensions}
  end

  defp project_server(server) when is_map(server) do
    server =
      server
      |> transport()
      |> Map.reject(fn
        {key, value} when key in ~w(title description note) -> is_binary(value)
        {"icons", value} -> is_list(value) and Enum.all?(value, &is_map/1)
        _ -> false
      end)

    case server do
      %{"type" => "stdio", "cwd" => "."} -> {Map.put(server, "cwd", "${PLUGIN_ROOT}"), nil}
      %{"type" => type} when type in @remote -> project_remote(server)
      _ -> {server, nil}
    end
  end

  defp project_server(server), do: {server, nil}

  defp transport(%{"type" => "http"} = server), do: Map.put(server, "type", "streamable-http")
  defp transport(%{"type" => _} = server), do: server
  defp transport(%{"command" => _} = server), do: Map.put(server, "type", "stdio")
  defp transport(%{"url" => _} = server), do: Map.put(server, "type", "streamable-http")
  defp transport(server), do: server

  defp project_remote(server) do
    native = Map.take(server, @auth)
    portable = Map.drop(server, @auth)

    cond do
      native == %{} ->
        {portable, nil}

      valid_auth?(native) and no_auth_header?(portable["headers"]) ->
        requirements = Map.take(native, ~w(oauth_resource scopes))
        {portable, if(MCP.valid?(portable), do: requirements)}

      true ->
        # Retain the incompatible field names for loader diagnostics, without copying secrets.
        keys = Map.new(native, fn {key, _value} -> {key, nil} end)
        {Map.merge(Map.delete(portable, "headers"), keys), nil}
    end
  end

  defp valid_auth?(native) do
    (Map.has_key?(native, "oauth") or Map.has_key?(native, "oauth_resource")) and
      Enum.all?(native, fn
        {"oauth", settings} -> valid_client?(settings)
        {"oauth_resource", uri} -> resource?(uri)
        {"scopes", scopes} -> is_list(scopes) and Enum.all?(scopes, &scope?/1)
      end)
  end

  defp valid_client?(settings) when is_map(settings) do
    Enum.all?(settings, fn
      {key, value} when key in ["client_id", "client_secret"] ->
        is_binary(value) and value != ""

      {"callback_port", port} ->
        is_integer(port) and port in 1..65_535

      {"callback_url", url} ->
        valid_callback?(url, settings["callback_port"])

      _ ->
        false
    end)
  end

  defp valid_client?(_), do: false

  defp valid_callback?(url, port) when is_binary(url) do
    with {:ok, %URI{scheme: "http", host: host} = uri} <- URI.new(url) do
      host in ["127.0.0.1", "::1", "localhost"] and is_nil(uri.userinfo) and
        is_nil(uri.fragment) and (is_nil(port) or uri.port == port)
    else
      _ -> false
    end
  end

  defp valid_callback?(_, _), do: false

  defp resource?(url) when is_binary(url) do
    String.starts_with?(url, "https://") and
      MCP.valid?(%{"type" => "streamable-http", "url" => url})
  end

  defp resource?(_), do: false

  defp scope?(value) when is_binary(value),
    do: Regex.match?(~r/\A[\x21\x23-\x5b\x5d-\x7e]+\z/, value)

  defp scope?(_), do: false

  defp no_auth_header?(nil), do: true

  defp no_auth_header?(headers) when is_map(headers),
    do: not Enum.any?(Map.keys(headers), &(String.downcase(&1) == "authorization"))

  defp no_auth_header?(_), do: false
end
