defmodule Backplane.Plugins.MarketplaceSnapshot do
  @moduledoc false
  alias Backplane.PluginProtocol.Path, as: PackagePath
  alias Formata.JSONSchema.Formats

  @metadata ~w(name version description author homepage repository license keywords)
  @native_backup ".backplane/native/mcp.json"

  # Codex and portable clients share .agents/plugins. Native clients can share the
  # same resource directory unless they require different bytes at an existing path.
  def native(files, mapping, name, limits) do
    modes =
      for entry <- mapping,
          {path, mode} <- entry.file_modes,
          into: %{},
          do: {entry.path <> "/" <> path, mode}

    {files, modes, entries} =
      Enum.reduce(mapping, {files, modes, %{}}, fn entry, {output, modes, entries} ->
        package =
          Map.new(entry.file_modes, fn {path, _} -> {path, files[entry.path <> "/" <> path]} end)

        manifest = Formata.JSON.decode!(package["plugin.json"])
        output = put_files(output, entry.path, client_files("codex", manifest, package))

        Enum.reduce(
          ~w(cursor claude),
          {output, modes, entries},
          &add_plugin(&1, entry, manifest, package, &2)
        )
      end)

    files =
      Enum.reduce(~w(cursor claude), files, fn client, acc ->
        index = %{
          "name" => name,
          "owner" => %{"name" => "Backplane"},
          "plugins" => Enum.reverse(Map.get(entries, client, []))
        }

        Map.put(acc, ".#{client}-plugin/marketplace.json", json(index))
      end)

    case PackagePath.validate_files(files, limits) do
      :ok ->
        {:ok, files, modes}

      {:error, limit} when limit in [:too_many_files, :package_too_large] ->
        {:error, :marketplace_too_large}

      error ->
        error
    end
  end

  defp add_plugin(client, entry, manifest, package, {files, modes, entries}) do
    additions = client_files(client, manifest, package)

    separate? =
      Enum.any?(additions, fn {path, bytes} ->
        Map.has_key?(package, path) and package[path] != bytes
      end)

    base = if separate?, do: "native/" <> client <> "/" <> entry.plugin_id, else: entry.path

    output = if separate?, do: Map.merge(package, additions), else: additions

    files = put_files(files, base, output)

    modes =
      if separate?,
        do:
          Enum.reduce(entry.file_modes, modes, fn {path, mode}, acc ->
            Map.put(acc, base <> "/" <> path, mode)
          end),
        else: modes

    source = if client == "claude", do: "./" <> base, else: base
    row = %{"name" => manifest["name"], "source" => source}
    {files, modes, Map.update(entries, client, [row], &[row | &1])}
  end

  defp put_files(files, base, package) do
    Enum.reduce(package, files, fn {path, bytes}, acc ->
      Map.put(acc, base <> "/" <> path, bytes)
    end)
  end

  defp client_files(client, manifest, package) do
    path = ".#{client}-plugin/plugin.json"

    if Map.has_key?(package, path) do
      # Normalization saved the author's root MCP document before replacing it
      # with portable discovery. Native manifests can reference those exact bytes.
      if client != "codex" and package[@native_backup],
        do: %{"mcp.json" => package[@native_backup]},
        else: %{}
    else
      metadata = native_metadata(client, manifest)

      metadata =
        if client != "claude" and
             Enum.any?(Map.keys(package), &String.starts_with?(&1, "skills/")),
           do: Map.put(metadata, "skills", "./skills"),
           else: metadata

      {metadata, configs} = native_mcp(client, metadata, package)
      Map.put(configs, path, json(metadata))
    end
  end

  defp native_metadata("cursor", manifest) do
    fields =
      manifest
      |> Map.take(@metadata)
      |> Map.reject(fn {key, value} ->
        key in ["homepage", "repository"] and Formats.validate("uri", value) != :ok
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

  defp native_mcp(client, metadata, package) do
    with bytes when is_binary(bytes) <- package["mcp.json"],
         {:ok, %{"mcpServers" => servers}} when is_map(servers) and map_size(servers) > 0 <-
           Formata.JSON.decode(bytes) do
      servers =
        for {name, config} <- servers,
            is_map(config),
            server = native_server(client, config),
            server != nil,
            into: %{},
            do: {name, server}

      case client do
        "claude" ->
          {metadata, %{".mcp.json" => json(%{"mcpServers" => servers})}}

        "codex" ->
          {Map.put(metadata, "mcpServers", servers), %{}}

        "cursor" ->
          path = ".cursor-plugin/mcp.json"

          {Map.put(metadata, "mcpServers", "./" <> path),
           %{path => json(%{"mcpServers" => servers})}}
      end
    else
      _ -> {metadata, %{}}
    end
  end

  defp native_server(client, %{"type" => "stdio", "command" => command} = server)
       when is_binary(command) do
    {root, data} =
      case client do
        "codex" -> {"${PLUGIN_ROOT}", "${PLUGIN_DATA}"}
        "cursor" -> {"${CURSOR_PLUGIN_ROOT}", "${PLUGIN_DATA}"}
        "claude" -> {"${CLAUDE_PLUGIN_ROOT}", "${CLAUDE_PLUGIN_DATA}"}
      end

    fields = Map.take(server, ~w(type command args env cwd))

    fields =
      if client in ["cursor", "codex"] or Map.has_key?(fields, "cwd"),
        do: Map.update(fields, "cwd", root, &root_relative(&1, root)),
        else: fields

    fields
    |> Map.update!("command", &root_relative(&1, root))
    |> expand_paths(root, data)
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

  defp json(value), do: Formata.JSON.encode!(value, pretty: true)
end
