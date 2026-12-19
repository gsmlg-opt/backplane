defmodule Backplane.Plugins.MarketplaceSnapshot do
  @moduledoc false
  alias Backplane.PluginProtocol.Path, as: PackagePath
  alias Formata.JSONSchema.Formats

  @metadata ~w(name version description author homepage repository license keywords)
  @native_backup ".backplane/native/mcp.json"

  # One repository. Codex reads .agents/plugins. Each other client reads its own
  # marketplace index. Clients share a plugin directory until their generated
  # files would overwrite different bytes.
  @codex_index ".agents/plugins/marketplace.json"
  @clients [
    %{id: "codex", manifest: ".codex-plugin/plugin.json", index: @codex_index, source: :codex},
    %{
      id: "cursor",
      manifest: ".cursor-plugin/plugin.json",
      index: ".cursor-plugin/marketplace.json",
      source: :bare
    },
    %{
      id: "claude",
      manifest: ".claude-plugin/plugin.json",
      index: ".claude-plugin/marketplace.json",
      source: :relative
    },
    %{
      id: "grok",
      manifest: ".grok-plugin/plugin.json",
      index: ".grok-plugin/marketplace.json",
      source: :grok
    },
    %{
      id: "agy",
      manifest: ".antigravity-plugin/plugin.json",
      index: ".agy-plugin/marketplace.json",
      source: :relative
    },
    %{
      id: "sigma",
      manifest: ".sigma-plugin/plugin.json",
      index: ".sigma-plugin/marketplace.json",
      source: :relative
    },
    %{
      id: "synapsis",
      manifest: ".synapsis-plugin/plugin.json",
      index: ".synapsis-plugin/marketplace.json",
      source: :relative
    }
  ]

  def native(files, mapping, name, limits) do
    # Rebuild the Codex index too, since an authored manifest may need its
    # original mcp.json in a separate native tree.
    files = Map.delete(files, @codex_index)

    modes =
      for entry <- mapping,
          {path, mode} <- entry.file_modes,
          into: %{},
          do: {entry.path <> "/" <> path, mode}

    output = %{
      files: files,
      modes: modes,
      entries: %{},
      bytes:
        Enum.reduce(files, 0, fn {path, bytes}, n -> n + byte_size(path) + byte_size(bytes) end),
      max_bytes: Keyword.get(limits, :max_total_bytes, 67_108_864),
      max_files: Keyword.get(limits, :max_files, 10_000)
    }

    with {:ok, output} <- check_limits(output),
         {:ok, output} <- reduce_ok(mapping, output, &project/2),
         {:ok, output} <- reduce_ok(@clients, output, &index(&1, name, &2)),
         :ok <- PackagePath.validate_files(output.files, limits) do
      {:ok, output.files, output.modes}
    end
  end

  defp project(entry, output) do
    package =
      Map.new(entry.file_modes, fn {path, _} ->
        {path, output.files[entry.path <> "/" <> path]}
      end)

    with {:ok, %{"name" => name} = manifest} when is_binary(name) <-
           object(package["plugin.json"]),
         {:ok, servers} <- portable_servers(package["mcp.json"]) do
      reduce_ok(@clients, output, fn client, acc ->
        with {:ok, additions} <- client_files(client, manifest, package, servers) do
          add_plugin(client, entry, name, package, additions, acc)
        end
      end)
    else
      _ -> {:error, :invalid_marketplace_json}
    end
  end

  defp portable_servers(nil), do: {:ok, %{}}

  defp portable_servers(bytes) do
    with {:ok, %{"mcpServers" => servers}} when is_map(servers) <- object(bytes) do
      {:ok, servers}
    else
      _ -> {:error, :invalid_marketplace_json}
    end
  end

  defp object(bytes) when is_binary(bytes) and byte_size(bytes) <= 1_048_576 do
    case Formata.JSON.decode(bytes) do
      {:ok, value} when is_map(value) -> {:ok, value}
      _ -> {:error, :invalid_marketplace_json}
    end
  end

  defp object(_), do: {:error, :invalid_marketplace_json}

  defp add_plugin(client, entry, name, package, additions, output) do
    separate? =
      Enum.any?(additions, fn {path, bytes} ->
        full = entry.path <> "/" <> path
        Map.has_key?(output.files, full) and output.files[full] != bytes
      end)

    base = if separate?, do: "native/" <> client.id <> "/" <> entry.plugin_id, else: entry.path
    files = if separate?, do: Map.merge(package, additions), else: additions

    with {:ok, output} <-
           reduce_ok(files, output, fn {path, bytes}, acc ->
             put_file(acc, base <> "/" <> path, bytes, entry.file_modes[path])
           end) do
      row = %{"name" => name, "source" => index_source(client.source, base)}
      entries = Map.update(output.entries, client.id, [row], &[row | &1])
      {:ok, %{output | entries: entries}}
    end
  end

  defp index(client, name, output) do
    plugins = Enum.reverse(Map.get(output.entries, client.id, []))
    index = %{"name" => name, "plugins" => plugins}

    index =
      if client.id == "codex", do: index, else: Map.put(index, "owner", %{"name" => "Backplane"})

    put_file(output, client.index, json(index), nil)
  end

  defp index_source(:codex, base), do: %{"source" => "local", "path" => "./" <> base}
  defp index_source(:bare, base), do: base
  defp index_source(:relative, base), do: "./" <> base
  defp index_source(:grok, base), do: %{"type" => "local", "path" => "./" <> base}

  defp put_file(output, path, bytes, mode) do
    if Map.has_key?(output.files, path) do
      {:ok, output}
    else
      modes = if mode, do: Map.put(output.modes, path, mode), else: output.modes
      size = output.bytes + byte_size(path) + byte_size(bytes)

      check_limits(%{
        output
        | files: Map.put(output.files, path, bytes),
          bytes: size,
          modes: modes
      })
    end
  end

  defp check_limits(output) do
    if map_size(output.files) > output.max_files or output.bytes > output.max_bytes,
      do: {:error, :marketplace_too_large},
      else: {:ok, output}
  end

  defp reduce_ok(items, acc, fun) do
    Enum.reduce_while(items, {:ok, acc}, fn item, {:ok, current} ->
      case fun.(item, current) do
        {:ok, _} = next -> {:cont, next}
        error -> {:halt, error}
      end
    end)
  end

  defp client_files(client, manifest, package, servers) do
    path = client.manifest

    if Map.has_key?(package, path) do
      with {:ok, _} <- object(package[path]) do
        # Authored manifests keep their own MCP references and original bytes.
        if client.id not in ["sigma", "synapsis"] and is_binary(package[@native_backup]) do
          with {:ok, _} <- object(package[@native_backup]),
               do: {:ok, %{"mcp.json" => package[@native_backup]}}
        else
          {:ok, %{}}
        end
      end
    else
      metadata = native_metadata(client.id, manifest)

      metadata =
        if client.id in ["cursor", "codex"] and
             Enum.any?(Map.keys(package), &String.starts_with?(&1, "skills/")),
           do: Map.put(metadata, "skills", "./skills"),
           else: metadata

      {metadata, configs} = native_mcp(client.id, metadata, servers)
      {:ok, Map.put(configs, path, json(metadata))}
    end
  end

  defp native_metadata("cursor", manifest) do
    fields =
      manifest
      |> Map.take(@metadata)
      |> Map.reject(fn {key, value} ->
        key in ["homepage", "repository"] and
          (not is_binary(value) or Formats.validate("uri", value) != :ok)
      end)

    case fields["author"] do
      %{"name" => name} = author when is_binary(name) and name != "" ->
        email = author["email"]

        contact =
          if is_binary(email) and Formats.validate("email", email) == :ok,
            do: Map.take(author, ["name", "email"]),
            else: %{"name" => name}

        Map.put(fields, "author", contact)

      _ ->
        Map.delete(fields, "author")
    end
  end

  defp native_metadata(_, manifest), do: Map.take(manifest, @metadata)

  defp native_mcp(client, metadata, servers)
       when client in ["sigma", "synapsis"] or map_size(servers) == 0,
       do: {metadata, %{}}

  defp native_mcp(client, metadata, servers) do
    servers =
      for {name, config} <- servers,
          is_map(config),
          server = native_server(client, config),
          server != nil,
          into: %{},
          do: {name, server}

    case client do
      id when id in ["claude", "grok"] ->
        {metadata, %{".mcp.json" => json(%{"mcpServers" => servers})}}

      "codex" ->
        {Map.put(metadata, "mcpServers", servers), %{}}

      "cursor" ->
        path = ".cursor-plugin/mcp.json"

        {Map.put(metadata, "mcpServers", "./" <> path),
         %{path => json(%{"mcpServers" => servers})}}

      "agy" ->
        {metadata, %{"mcp_config.json" => json(%{"mcpServers" => servers})}}
    end
  end

  defp native_server(client, %{"type" => "stdio", "command" => command} = server)
       when is_binary(command) do
    {root, data} =
      case client do
        "codex" -> {"${PLUGIN_ROOT}", "${PLUGIN_DATA}"}
        "cursor" -> {"${CURSOR_PLUGIN_ROOT}", "${PLUGIN_DATA}"}
        "claude" -> {"${CLAUDE_PLUGIN_ROOT}", "${CLAUDE_PLUGIN_DATA}"}
        "grok" -> {"${GROK_PLUGIN_ROOT}", "${GROK_PLUGIN_DATA}"}
        "agy" -> {"${PLUGIN_ROOT}", "${PLUGIN_DATA}"}
      end

    fields = Map.take(server, ~w(type command args env cwd))

    fields =
      if client in ["cursor", "codex", "grok", "agy"] or Map.has_key?(fields, "cwd"),
        do: Map.update(fields, "cwd", root, &root_relative(&1, root)),
        else: fields

    fields = if client == "agy", do: Map.delete(fields, "type"), else: fields

    fields
    |> Map.update!("command", &root_relative(&1, root))
    |> expand_paths(root, data)
  end

  defp native_server("agy", %{"type" => type, "url" => url} = server)
       when type in ~w(http streamable-http sse) and is_binary(url) do
    server
    |> Map.take(~w(headers))
    |> Map.put("serverUrl", url)
  end

  defp native_server(_client, %{"type" => type, "url" => url} = server)
       when type in ~w(http streamable-http sse) and is_binary(url) do
    server
    |> Map.take(~w(type url headers))
    |> Map.put("type", if(type == "sse", do: "sse", else: "http"))
  end

  defp native_server(_, _), do: nil

  defp root_relative("./" <> path, root), do: root <> "/" <> path
  defp root_relative(value, _root), do: value

  defp expand_paths(value, root, data) when is_binary(value),
    do: value |> String.replace("${PLUGIN_ROOT}", root) |> String.replace("${PLUGIN_DATA}", data)

  defp expand_paths(value, root, data) when is_list(value),
    do: Enum.map(value, &expand_paths(&1, root, data))

  defp expand_paths(value, root, data) when is_map(value),
    do: Map.new(value, fn {key, val} -> {key, expand_paths(val, root, data)} end)

  defp expand_paths(value, _, _), do: value

  # Explicit object order keeps Git object IDs stable across replicas including
  # large maps (e.g. a package with hundreds of executable resources).
  @doc false
  def json(value), do: Formata.JSON.encode!(ordered(value), pretty: true)

  defp ordered(map) when is_map(map) do
    map
    |> Enum.map(fn {key, value} -> {to_string(key), ordered(value)} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Formata.JSON.OrderedObject.new()
  end

  defp ordered(list) when is_list(list), do: Enum.map(list, &ordered/1)
  defp ordered(value), do: value
end
