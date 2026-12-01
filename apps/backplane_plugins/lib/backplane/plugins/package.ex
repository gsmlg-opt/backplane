defmodule Backplane.Plugins.Package do
  @moduledoc "Preserve native plugin files while adding portable discovery metadata."

  alias Backplane.PluginProtocol.{Manifest, Path}

  @native_manifests [".codex-plugin/plugin.json", ".cursor-plugin/plugin.json"]
  @claude_manifest ".claude-plugin/plugin.json"
  @default_skill_dirs ["skills", "./skills", "skills/", "./skills/"]
  @portable_fields ~w(name version description author homepage repository license keywords)
  @mcp_schema "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json"
  @native_mcp_backup ".backplane/native/mcp.json"

  def normalize(files) do
    with {:ok, normalized, _modes} <- normalize(files, %{}), do: {:ok, normalized}
  end

  def normalize(files, modes) when is_map(files) and is_map(modes) do
    with :ok <- Path.validate_files(files) do
      if Map.has_key?(files, "plugin.json") do
        {:ok, files, modes}
      else
        case Enum.filter(@native_manifests, &Map.has_key?(files, &1)) do
          [path] ->
            normalize_native(files, modes, path)

          [] when is_map_key(files, @claude_manifest) ->
            normalize_native(files, modes, @claude_manifest)

          [] ->
            {:ok, files, modes}

          _ ->
            {:error, :ambiguous_native_manifest}
        end
      end
    end
  end

  def normalize(files, _) when is_map(files), do: {:error, :invalid_modes}
  def normalize(_, _), do: {:error, :invalid_files}

  defp normalize_native(files, modes, path) do
    with {:ok, manifest} when is_map(manifest) <- Formata.JSON.decode(files[path]),
         {:ok, files, modes} <- native_skills(files, modes, path, manifest["skills"]),
         {:ok, files} <- native_mcp(files, manifest) do
      portable =
        manifest
        |> Map.take(@portable_fields)
        |> Map.put("$schema", Manifest.schema())

      files = Map.put(files, "plugin.json", Formata.JSON.encode!(portable))
      with :ok <- Path.validate_files(files), do: {:ok, files, modes}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_native_manifest}
    end
  end

  defp native_skills(files, modes, _, nil), do: {:ok, files, modes}

  defp native_skills(files, modes, _, dir) when dir in @default_skill_dirs,
    do: {:ok, files, modes}

  defp native_skills(files, modes, _, [dir]) when dir in @default_skill_dirs,
    do: {:ok, files, modes}

  defp native_skills(_, _, ".cursor-plugin/plugin.json", _),
    do: {:error, :unsupported_native_skill_paths}

  defp native_skills(files, modes, _, declaration) do
    skill_dirs =
      for path <- Map.keys(files),
          String.ends_with?(path, "/SKILL.md"),
          do: Elixir.Path.dirname(path)

    children = Enum.group_by(skill_dirs, &Elixir.Path.dirname/1)

    roots =
      Enum.reduce_while(List.wrap(declaration), {:ok, MapSet.new()}, fn path, {:ok, selected} ->
        case declared_skills(path, files, children) do
          {:ok, dirs} -> {:cont, {:ok, Enum.into(dirs, selected)}}
          error -> {:halt, error}
        end
      end)

    with {:ok, selected} <- roots, do: mirror_skills(files, modes, selected)
  end

  # The portable loader already discovers the default skills/ collection.
  defp declared_skills(path, _, _) when path in @default_skill_dirs, do: {:ok, []}

  defp declared_skills(path, files, children) when is_binary(path) do
    dir = path |> String.replace_prefix("./", "") |> String.replace_suffix("/", "")

    cond do
      not Path.safe?(dir) -> {:error, :unsafe_native_skill_path}
      Map.has_key?(files, dir <> "/SKILL.md") -> {:ok, [dir]}
      Map.has_key?(children, dir) -> Map.fetch(children, dir)
      true -> {:error, :missing_native_skill_path}
    end
  end

  defp declared_skills(_, _, _), do: {:error, :unsupported_native_skill_paths}

  defp mirror_skills(files, modes, selected) do
    mirrors =
      for dir <- selected,
          name = Elixir.Path.basename(dir),
          dir != "skills/" <> name,
          into: %{},
          do: {dir, name}

    names = Map.values(mirrors)

    existing =
      for "skills/" <> path <- Map.keys(files),
          [name, _] <- [String.split(path, "/", parts: 2)],
          into: MapSet.new(),
          do: name

    if length(names) != length(Enum.uniq(names)) or
         Enum.any?(names, &MapSet.member?(existing, &1)) do
      {:error, :native_skill_path_collision}
    else
      aliases =
        for src <- Map.keys(files),
            dir <- parent_directories(src),
            name = mirrors[dir],
            is_binary(name),
            do: {src, "skills/" <> name <> String.replace_prefix(src, dir, "")}

      skills = Map.new(aliases, fn {src, dest} -> {dest, Map.fetch!(files, src)} end)
      skill_modes = Map.new(aliases, fn {src, dest} -> {dest, Map.get(modes, src, 0o644)} end)
      {:ok, Map.merge(files, skills), Map.merge(modes, skill_modes)}
    end
  end

  defp parent_directories(path) do
    path |> String.split("/") |> Enum.drop(-1) |> Enum.scan(&(&2 <> "/" <> &1))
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
