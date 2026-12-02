defmodule Backplane.Admin.PluginContents do
  @moduledoc "Read-only inventory of the components in a stored plugin package."

  use Gettext, backend: Backplane.Admin.Gettext
  alias Backplane.McpProtocol.Logging.Redaction
  alias Backplane.PluginProtocol.{Archive, Manifest}
  alias Backplane.SkillProtocol.Parser

  @native_manifests ~w(.codex-plugin/plugin.json .claude-plugin/plugin.json .cursor-plugin/plugin.json)

  def read(%{artifact: bytes}) do
    with {:ok, files} <- Archive.unpack(bytes),
         manifest = json_file(files, "plugin.json"),
         {:ok, _warnings} <- Manifest.validate(manifest) do
      extensions = object_keys(manifest["extensions"])
      manifests = Enum.map(@native_manifests, &json_file(files, &1))

      hook_files =
        ~w(hooks/hooks.json hooks.json .cursor/hooks.json) ++
          Enum.map(extensions, &(&1 <> "/hooks/hooks.json"))

      groups = [
        {dgettext("admin", "Skills"), skills(files)},
        {dgettext("admin", "MCP servers"), mcp_servers(files)},
        {dgettext("admin", "Hooks"), declared_items("hooks", hook_files, manifests, files)},
        {dgettext("admin", "Agents"), documents(files, "agents/", [".md"])},
        {dgettext("admin", "Commands"), documents(files, "commands/", [".md"])},
        {dgettext("admin", "Rules"), documents(files, "rules/", [".md", ".mdc"])},
        {dgettext("admin", "Apps"), declared_items("apps", [".app.json"], manifests, files)},
        {dgettext("admin", "Extensions"), Enum.map(extensions, &item/1)}
      ]

      {:ok,
       for {label, [_ | _] = items} <- groups do
         {label, items |> Enum.uniq() |> Enum.sort_by(&{&1.name, &1.detail})}
       end}
    else
      _ -> :error
    end
  end

  defp skills(files) do
    for {path, bytes} <- files,
        ["skills", directory, "SKILL.md"] <- [String.split(path, "/", parts: 3)] do
      document_item(bytes, directory, path)
    end
  end

  defp document_item(bytes, default_name, path) do
    case Parser.parse(bytes) do
      {:ok, document} ->
        item(text_or(document.name, default_name), text_or(document.description, path))

      {:error, _} ->
        item(default_name, path)
    end
  end

  defp text_or(value, _fallback) when is_binary(value) and value != "", do: value
  defp text_or(_value, fallback), do: fallback

  defp mcp_servers(files) do
    case json_file(files, "mcp.json") do
      %{"mcpServers" => servers} when is_map(servers) ->
        Enum.map(servers, fn {name, server} -> mcp_item(name, server) end)

      _ ->
        []
    end
  end

  defp mcp_item(name, %{"type" => "stdio"} = server) do
    detail = command_line(server["command"], Map.get(server, "args", []))
    %{name: name, transport: "stdio", detail: detail}
  end

  defp mcp_item(name, %{"type" => type} = server) when type in ~w(http streamable-http sse),
    do: %{name: name, transport: "http", detail: display_url(server["url"])}

  defp mcp_item(name, _), do: item(name)

  defp command_line(command, args) when is_binary(command) and command != "" and is_list(args) do
    if Enum.all?(args, &is_binary/1) do
      {args, _} = Enum.map_reduce(args, false, &display_arg/2)
      Enum.map_join([command | args], " ", &quote_arg/1)
    end
  end

  defp command_line(_, _), do: nil

  defp display_arg(_, true), do: {"[REDACTED]", false}

  defp display_arg(arg, false) do
    case Regex.run(~r/\A([-\w]+)=(.*)\z/s, arg, capture: :all_but_first) do
      [key, value] ->
        value = if private_parameter?(key), do: "[REDACTED]", else: display_value(value)
        {key <> "=" <> value, false}

      _ ->
        {display_value(arg), String.starts_with?(arg, "-") and private_parameter?(arg)}
    end
  end

  defp display_value(value) do
    if String.starts_with?(String.downcase(value), ["https://", "http://"]),
      do: display_url(value) || "[REDACTED]",
      else: Redaction.redact(value)
  end

  defp quote_arg(arg) do
    if Regex.match?(~r/\A[a-zA-Z0-9_@%+=:,.\/-]+\z/, arg),
      do: arg,
      else: "'" <> String.replace(arg, "'", "'\\''") <> "'"
  end

  defp display_url(url) when is_binary(url) do
    with {:ok, uri} <- URI.new(url),
         true <- uri.scheme in ["https", "http"] and is_binary(uri.host) and uri.host != "" do
      URI.to_string(%{uri | userinfo: nil, query: public_query(uri.query), fragment: nil})
    else
      _ -> nil
    end
  end

  defp display_url(_), do: nil

  defp public_query(nil), do: nil

  defp public_query(query) do
    public =
      Enum.reject(String.split(query, "&"), fn pair ->
        key = pair |> String.split("=", parts: 2) |> hd() |> URI.decode_www_form()
        not String.valid?(key) or private_parameter?(key)
      end)

    if public != [], do: Enum.join(public, "&")
  end

  defp private_parameter?(key) do
    normalized = key |> String.trim_leading("-") |> String.replace("-", "_") |> Macro.underscore()

    key in ["-H", "-u"] or
      Regex.match?(
        ~r/(?:^|_)(?:auth|authorization|headers?|cookie|password|passwd|pwd|secret|token|key|apikey|access_key_id|credentials?|signature|sig|code|assertion|verifier|state)$/,
        normalized
      )
  end

  defp declared_items(key, defaults, manifests, files) do
    declarations = Enum.flat_map(manifests, &List.wrap(&1[key]))

    (defaults ++ declarations)
    |> Enum.flat_map(fn
      path when is_binary(path) ->
        file = String.replace_prefix(path, "./", "")
        object_keys(json_file(files, file)[key])

      config when is_map(config) ->
        object_keys(Map.get(config, key, config))

      _ ->
        []
    end)
    |> Enum.map(&item/1)
  end

  defp documents(files, prefix, extensions) do
    for {path, bytes} <- files,
        String.starts_with?(path, prefix),
        Path.extname(path) in extensions do
      name = path |> String.replace_prefix(prefix, "") |> Path.rootname()
      document_item(bytes, name, path)
    end
  end

  defp json_file(files, path) do
    with bytes when is_binary(bytes) <- files[path],
         {:ok, object} when is_map(object) <- JSON.decode(bytes) do
      object
    else
      _ -> %{}
    end
  end

  defp object_keys(object) when is_map(object), do: Map.keys(object)
  defp object_keys(_), do: []

  defp item(name, detail \\ nil), do: %{name: name, detail: detail}
end
