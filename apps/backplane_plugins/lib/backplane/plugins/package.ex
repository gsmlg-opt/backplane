defmodule Backplane.Plugins.Package do
  @moduledoc "Preserve native plugin files while adding portable discovery metadata."

  alias Backplane.PluginProtocol.{Manifest, Path}

  @native_manifests [".codex-plugin/plugin.json", ".cursor-plugin/plugin.json"]
  @portable_fields ~w(name version description author homepage repository license keywords)
  @mcp_schema "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json"
  @native_mcp_backup ".backplane/native/mcp.json"

  def normalize(files) when is_map(files) do
    with :ok <- Path.validate_files(files) do
      if Map.has_key?(files, "plugin.json") do
        {:ok, files}
      else
        case Enum.filter(@native_manifests, &Map.has_key?(files, &1)) do
          [path] -> normalize_native(files, path)
          [] -> {:ok, files}
          _ -> {:error, :ambiguous_native_manifest}
        end
      end
    end
  end

  def normalize(_), do: {:error, :invalid_files}

  defp normalize_native(files, path) do
    with {:ok, manifest} when is_map(manifest) <- Formata.JSON.decode(files[path]),
         :ok <- validate_skills(manifest),
         {:ok, files} <- native_mcp(files, manifest) do
      portable =
        manifest
        |> Map.take(@portable_fields)
        |> Map.put("$schema", Manifest.schema())

      {:ok, Map.put(files, "plugin.json", Formata.JSON.encode!(portable))}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_native_manifest}
    end
  end

  defp validate_skills(manifest) do
    if Map.get(manifest, "skills") in [
         nil,
         "skills",
         "./skills",
         "skills/",
         "./skills/",
         ["skills"],
         ["./skills"],
         ["skills/"],
         ["./skills/"]
       ],
       do: :ok,
       else: {:error, :unsupported_native_skill_paths}
  end

  defp native_mcp(files, _manifest) when is_map_key(files, "mcp.json") do
    case Formata.JSON.decode(files["mcp.json"]) do
      {:ok, %{"$schema" => @mcp_schema}} ->
        {:ok, files}

      {:ok, %{"$schema" => _}} ->
        {:error, :unsupported_native_mcp_config}

      {:ok, %{"mcpServers" => servers} = config}
      when is_map(servers) and map_size(config) == 1 ->
        preserve_root_mcp(files, servers)

      _ ->
        {:error, :unsupported_native_mcp_config}
    end
  end

  defp native_mcp(files, manifest) do
    reference = Map.get(manifest, "mcpServers", ".mcp.json")

    with {:ok, config} <- mcp_config(files, reference, Map.has_key?(manifest, "mcpServers")),
         {:ok, servers} <- mcp_servers(config) do
      {:ok, Map.put(files, "mcp.json", portable_mcp(servers))}
    end
  end

  defp preserve_root_mcp(files, servers) do
    if Map.has_key?(files, @native_mcp_backup) do
      {:error, :native_mcp_backup_collision}
    else
      preserved =
        files
        |> Map.put(@native_mcp_backup, files["mcp.json"])
        |> Map.put("mcp.json", portable_mcp(servers))

      with :ok <- Path.validate_files(preserved), do: {:ok, preserved}
    end
  end

  defp portable_mcp(servers) do
    Formata.JSON.encode!(%{
      "$schema" => @mcp_schema,
      "mcpServers" => Map.new(servers, fn {name, server} -> {name, transport(server)} end)
    })
  end

  defp mcp_config(_files, config, _required) when is_map(config), do: {:ok, config}

  defp mcp_config(files, reference, required) when is_binary(reference) do
    path = String.replace_prefix(reference, "./", "")

    if Path.safe?(path) do
      case Map.fetch(files, path) do
        {:ok, bytes} -> Formata.JSON.decode(bytes)
        :error when not required -> {:ok, %{}}
        :error -> {:error, :missing_native_mcp_config}
      end
    else
      {:error, :unsafe_native_mcp_path}
    end
  end

  defp mcp_config(_, _, _), do: {:error, :invalid_native_mcp_config}

  defp mcp_servers(%{"$schema" => @mcp_schema, "mcpServers" => servers} = config)
       when is_map(servers) and map_size(config) == 2,
       do: {:ok, servers}

  defp mcp_servers(%{"$schema" => _}), do: {:error, :unsupported_native_mcp_config}

  defp mcp_servers(%{"mcpServers" => servers} = config)
       when is_map(servers) and map_size(config) == 1,
       do: {:ok, servers}

  defp mcp_servers(%{"mcpServers" => _}), do: {:error, :invalid_native_mcp_config}

  defp mcp_servers(servers) when is_map(servers) do
    if Enum.all?(servers, fn {name, server} -> is_binary(name) and is_map(server) end),
      do: {:ok, servers},
      else: {:error, :invalid_native_mcp_config}
  end

  defp mcp_servers(_), do: {:error, :invalid_native_mcp_config}

  defp transport(%{"type" => "http"} = server),
    do: server |> Map.put("type", "streamable-http") |> portable_remote()

  defp transport(%{"type" => type} = server) when type in ["streamable-http", "sse"],
    do: portable_remote(server)

  defp transport(%{"type" => _} = server), do: server
  defp transport(%{"command" => _} = server), do: Map.put(server, "type", "stdio")

  defp transport(%{"url" => _} = server),
    do: server |> Map.put("type", "streamable-http") |> portable_remote()

  defp transport(server), do: server

  defp portable_remote(server) do
    # Native files retain OAuth discovery metadata. Portable hosts bind authentication
    # for each server at runtime.
    server
    |> drop_native_auth("oauth_resource", &is_binary/1)
    |> drop_native_auth("oauth", &is_map/1)
  end

  defp drop_native_auth(server, key, valid?) do
    if valid?.(Map.get(server, key)), do: Map.delete(server, key), else: server
  end
end
