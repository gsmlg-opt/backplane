defmodule Backplane.HostAgent.PluginInstaller do
  @moduledoc """
  Installs packaged host-agent plugins for local agent runtimes.
  """

  @plugins %{
    "memory" => %{
      name: "backplane-memory",
      source_parts: ["integrations", "memory"],
      runtimes: %{
        "claude_code" => %{
          mode: :marketplace,
          uses_hook_client: true,
          marketplace_file: ".claude-plugin/marketplace.json",
          required_files: [
            ".claude-plugin/marketplace.json",
            "backplane-memory/.claude-plugin/plugin.json",
            "backplane-memory/hooks/hooks.json",
            "backplane-memory/.mcp.json",
            "backplane-memory/skills/backplane-memory/SKILL.md"
          ],
          target_parts: ["plugins", "claude"],
          next_steps: [
            "claude plugin marketplace add {target}",
            "claude plugin install backplane-memory@backplane-local"
          ],
          remove_steps: [
            "claude plugin uninstall backplane-memory@backplane-local",
            "claude plugin marketplace remove backplane-local"
          ]
        },
        "codex" => %{
          mode: :marketplace,
          uses_hook_client: true,
          marketplace_file: ".agents/plugins/marketplace.json",
          required_files: [
            ".agents/plugins/marketplace.json",
            "plugins/backplane-memory/.codex-plugin/plugin.json",
            "plugins/backplane-memory/.mcp.json",
            "plugins/backplane-memory/skills/backplane-memory/SKILL.md"
          ],
          target_parts: ["plugins", "codex"],
          next_steps: [
            "codex plugin marketplace add {target}",
            "codex plugin add backplane-memory@backplane-local",
            "Start Codex interactively once and trust the backplane-memory plugin hooks when prompted (Codex does not run plugin hooks until they are trusted)"
          ],
          remove_steps: [
            "codex plugin remove backplane-memory@backplane-local",
            "codex plugin marketplace remove backplane-local"
          ]
        },
        "cursor" => %{
          mode: :cursor_config,
          uses_hook_client: true,
          required_files: ["hooks.json", "mcp.json"],
          target_parts: [".cursor", "hooks.json"],
          next_steps: ["Restart Cursor"],
          remove_steps: ["Restart Cursor"]
        },
        "hermes" => %{
          required_files: [
            "README.md",
            "plugin.yaml",
            "__init__.py",
            "capture.py",
            "context.py",
            "delivery.py"
          ],
          # {path under the integrations root, name in the installed package}
          shared_files: [{"shared/INSTRUCTIONS.md", "INSTRUCTIONS.md"}],
          target_parts: [".hermes", "plugins", "backplane-memory"],
          next_steps: [
            "Enable the provider in the Hermes profile config " <>
              "(memory: provider: backplane-memory) or run: " <>
              "hermes memory setup backplane-memory",
            "Restart Hermes"
          ],
          remove_steps: ["hermes memory off", "Restart Hermes"]
        },
        "openclaw" => %{
          required_files: [
            "README.md",
            "package.json",
            "openclaw.plugin.json",
            "plugin.mjs",
            "contract.mjs",
            "journal.mjs",
            "client.mjs",
            "context.mjs",
            "service.mjs",
            "plugin.yaml"
          ],
          shared_files: [{"shared/INSTRUCTIONS.md", "INSTRUCTIONS.md"}],
          target_parts: [".openclaw", "extensions", "backplane-memory"],
          next_steps: [
            ~s(In ~/.openclaw/openclaw.json set plugins.slots.memory to "backplane-memory"),
            "In ~/.openclaw/openclaw.json set plugins.entries.backplane-memory.enabled " <>
              "and plugins.entries.backplane-memory.hooks.allowConversationAccess to true",
            "Restart OpenClaw"
          ],
          remove_steps: [
            "In ~/.openclaw/openclaw.json remove plugins.slots.memory and " <>
              "plugins.entries.backplane-memory",
            "Restart OpenClaw"
          ]
        }
      }
    }
  }

  alias Backplane.HostAgent.PluginInstaller.{CursorConfig, Directories}

  @hook_client_name "backplane-memory-hook"
  @default_host_agent_url "http://127.0.0.1:4222"

  @doc "Returns supported packaged plugin ids."
  def plugins, do: @plugins |> Map.keys() |> Enum.sort()

  @doc "Returns supported runtimes for a plugin."
  def runtimes(plugin) do
    with {:ok, _plugin, meta} <- plugin_meta(plugin) do
      meta.runtimes |> Map.keys() |> Enum.sort()
    end
  end

  @doc "Browses directories under the Host Agent user's home."
  def browse_directories(directory), do: Directories.browse(directory, home_dir(%{}))

  @doc "Installs the packaged plugin into the selected host directory."
  def install_in_directory(plugin, runtime, directory, opts \\ %{}) do
    with {:ok, plugin, plugin_meta} <- plugin_meta(plugin),
         {:ok, runtime, runtime_meta} <- runtime_meta(plugin, plugin_meta, runtime),
         {:ok, directory} <- Directories.resolve(directory, home_dir(opts)),
         target = Path.join(directory, target_name(plugin_meta, runtime_meta)),
         :ok <- check_custom_target(runtime_meta, target),
         {:ok, status} <- install(plugin, runtime, Map.put(opts, :custom_target, target)),
         :ok <- record_target(runtime_meta, target, opts) do
      {:ok, status}
    end
  end

  @doc "Returns install status for every supported plugin/runtime pair."
  def list(opts \\ %{}) when is_map(opts) do
    for plugin <- plugins_for_list(opts),
        runtime <- runtimes(plugin) do
      {:ok, status} = status(plugin, runtime, opts)
      status
    end
  end

  @doc "Returns only the packaged plugin identity and verified install flags for the heartbeat."
  def installation_report(opts \\ %{}) do
    for plugin <- plugins(), runtime <- runtimes(plugin) do
      Map.merge(%{"plugin" => plugin, "runtime" => runtime}, install_flags(plugin, runtime, opts))
    end
  end

  defp install_flags(plugin, runtime, opts) do
    case status(plugin, runtime, opts) do
      {:ok, row} -> Map.take(row, ~w(installed valid missing_files repair_supported))
      {:error, _reason} -> %{}
    end
  rescue
    _error -> %{}
  end

  @doc "Returns install status for one plugin/runtime pair."
  def status(plugin, runtime, opts \\ %{}) when is_map(opts) do
    with {:ok, plugin, plugin_meta} <- plugin_meta(plugin),
         {:ok, runtime, runtime_meta} <- runtime_meta(plugin, plugin_meta, runtime),
         {:ok, target_path} <- target_path(plugin_meta, runtime_meta, opts),
         {:ok, source_path} <- source_dir(runtime, plugin_meta, opts) do
      {:ok,
       status_map(plugin, runtime, source_path, target_path, plugin_meta, runtime_meta, opts)}
    end
  end

  @doc "Installs or updates a packaged plugin for a runtime."
  def install(plugin, runtime, opts \\ %{}) when is_map(opts) do
    with {:ok, plugin, plugin_meta} <- plugin_meta(plugin),
         {:ok, runtime, runtime_meta} <- runtime_meta(plugin, plugin_meta, runtime),
         {:ok, source_path} <- source_dir(runtime, plugin_meta, opts),
         :ok <- validate_source(source_path, runtime_meta),
         {:ok, target_path} <- target_path(plugin_meta, runtime_meta, opts),
         :ok <- check_recorded_contents(runtime_meta, target_path, opts),
         :ok <-
           install_files(
             plugin_meta,
             runtime_meta,
             source_path,
             target_path,
             parse_bool(opt(opts, :force), true),
             opts
           ) do
      {:ok,
       plugin
       |> status_map(runtime, source_path, target_path, plugin_meta, runtime_meta, opts)
       |> put_steps(runtime_meta, target_path, :next_steps)}
    end
  end

  @doc "Restores missing Hermes package files while preserving every existing file."
  def repair(plugin, runtime, opts \\ %{}) when is_map(opts) do
    with {:ok, plugin, plugin_meta} <- plugin_meta(plugin),
         {:ok, "hermes" = runtime, runtime_meta} <- runtime_meta(plugin, plugin_meta, runtime),
         {:ok, source} <- source_dir(runtime, plugin_meta, opts),
         :ok <- validate_source(source, runtime_meta),
         {:ok, target} <- target_path(plugin_meta, runtime_meta, opts),
         :ok <- existing_hermes_target(target, runtime_meta),
         :ok <- restore_missing_files(source, target, runtime_meta) do
      {:ok,
       plugin
       |> status_map(runtime, source, target, plugin_meta, runtime_meta, opts)
       |> put_steps(runtime_meta, target, :next_steps)}
    else
      {:ok, _runtime, _meta} -> {:error, :unsupported_repair}
      error -> error
    end
  end

  @doc "Removes a packaged plugin install for a runtime."
  def remove(plugin, runtime, opts \\ %{}) when is_map(opts) do
    with {:ok, plugin, plugin_meta} <- plugin_meta(plugin),
         {:ok, runtime, runtime_meta} <- runtime_meta(plugin, plugin_meta, runtime),
         {:ok, target_path} <- target_path(plugin_meta, runtime_meta, opts),
         :ok <- check_recorded_contents(runtime_meta, target_path, opts),
         :ok <- remove_runtime(runtime_meta, target_path, opts),
         :ok <- forget_target(runtime_meta, target_path, opts),
         :ok <- cleanup_hook_client(plugin_meta, runtime_meta, opts),
         {:ok, source_path} <- source_dir(runtime, plugin_meta, opts) do
      {:ok,
       plugin
       |> status_map(runtime, source_path, target_path, plugin_meta, runtime_meta, opts)
       |> put_steps(runtime_meta, target_path, :remove_steps)}
    end
  end

  defp plugin_meta(plugin) when is_atom(plugin), do: plugin |> Atom.to_string() |> plugin_meta()

  defp plugin_meta(plugin) when is_binary(plugin) do
    normalized =
      plugin
      |> String.downcase()
      |> String.trim()

    case Map.fetch(@plugins, normalized) do
      {:ok, meta} -> {:ok, normalized, meta}
      :error -> {:error, {:unsupported_plugin, plugin}}
    end
  end

  defp plugin_meta(plugin), do: {:error, {:unsupported_plugin, plugin}}

  defp plugins_for_list(opts) do
    case opt(opts, :plugin) do
      nil -> plugins()
      "" -> plugins()
      plugin -> if plugin in plugins(), do: [plugin], else: []
    end
  end

  defp runtime_meta(plugin, plugin_meta, runtime) when is_atom(runtime) do
    runtime |> Atom.to_string() |> then(&runtime_meta(plugin, plugin_meta, &1))
  end

  defp runtime_meta(plugin, plugin_meta, runtime) when is_binary(runtime) do
    normalized =
      runtime
      |> String.downcase()
      |> String.trim()

    case Map.fetch(plugin_meta.runtimes, normalized) do
      {:ok, meta} -> {:ok, normalized, meta}
      :error -> {:error, {:unsupported_runtime, plugin, runtime}}
    end
  end

  defp runtime_meta(plugin, _plugin_meta, runtime),
    do: {:error, {:unsupported_runtime, plugin, runtime}}

  defp source_dir(runtime, plugin_meta, opts) do
    source_root =
      opt(opts, :source_root) ||
        Application.get_env(:backplane_host_agent, :plugin_source_root) ||
        bundled_source_root(plugin_meta)

    source_path = Path.expand(Path.join(source_root, runtime))

    if File.dir?(source_path) do
      {:ok, source_path}
    else
      {:error, {:source_missing, source_path}}
    end
  end

  defp bundled_source_root(plugin_meta) do
    priv_root =
      case :code.priv_dir(:backplane_host_agent) do
        path when is_list(path) -> Path.join([to_string(path) | plugin_meta.source_parts])
        {:error, _reason} -> nil
      end

    if priv_root && File.dir?(priv_root) do
      priv_root
    else
      Path.expand(Path.join([__DIR__, "../../../../../" | plugin_meta.source_parts]))
    end
  end

  defp validate_source(source_path, %{required_files: required_files} = runtime_meta) do
    shared_root = Path.dirname(source_path)

    missing =
      Enum.find(required_files, &(not File.regular?(Path.join(source_path, &1)))) ||
        runtime_meta
        |> shared_files()
        |> Enum.map(&elem(&1, 0))
        |> Enum.find(&(not File.regular?(Path.join(shared_root, &1))))

    case missing do
      nil -> :ok
      file -> {:error, {:source_missing_file, file}}
    end
  end

  defp shared_files(runtime_meta), do: Map.get(runtime_meta, :shared_files, [])

  # Copies files shared by every runtime (next to the runtime package dirs) into the staged package.
  defp copy_shared_files(staging, source_path, runtime_meta) do
    Enum.reduce_while(shared_files(runtime_meta), :ok, fn {from, to}, :ok ->
      case File.cp(Path.join(Path.dirname(source_path), from), Path.join(staging, to)) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:file_error, reason, from}}}
      end
    end)
  end

  defp target_path(plugin_meta, runtime_meta, opts) do
    home_dir = home_dir(opts)

    path =
      Map.get(opts, :custom_target) || explicit_target(runtime_meta, home_dir, opts) ||
        recorded_target(runtime_meta, opts) ||
        Path.join([default_base(runtime_meta, home_dir, opts) | runtime_meta.target_parts])

    with :ok <- validate_target_path(path, home_dir, target_name(plugin_meta, runtime_meta)) do
      {:ok, path}
    end
  end

  defp explicit_target(%{mode: mode}, _home, _opts) when mode in [:marketplace, :cursor_config],
    do: nil

  defp explicit_target(_meta, home, opts) do
    case opt(opts, :target_path) do
      path when is_binary(path) and path != "" -> Path.expand(path, home)
      _other -> nil
    end
  end

  defp check_custom_target(%{mode: :cursor_config}, target) do
    Enum.reduce_while([target, Path.join(Path.dirname(target), "mcp.json")], :ok, fn path, :ok ->
      case File.lstat(path) do
        {:ok, %{type: :regular}} -> {:cont, :ok}
        {:error, :enoent} -> {:cont, :ok}
        _other -> {:halt, {:error, :invalid_install_directory}}
      end
    end)
  end

  defp check_custom_target(_meta, target) do
    case File.lstat(target) do
      {:ok, %{type: :directory}} -> :ok
      {:error, :enoent} -> :ok
      _other -> {:error, :invalid_install_directory}
    end
  end

  defp check_recorded_contents(%{mode: _mode}, _target, _opts), do: :ok

  defp check_recorded_contents(%{target_parts: [".hermes" | _]} = meta, target, opts) do
    if File.exists?(target) and opt(opts, :force) not in [false, "false"],
      do: existing_hermes_target(target, meta),
      else: :ok
  end

  defp check_recorded_contents(meta, target, opts) do
    if custom_target?(meta, target, opts) and File.dir?(target) and
         not managed_custom_target?(meta, target) and not installed_valid?(target, meta),
       do: {:error, :unexpected_target_contents},
       else: :ok
  end

  defp custom_target?(meta, target, opts),
    do: Map.get(opts, :custom_target) == target or recorded_target(meta, opts) == target

  defp managed_custom_target?(meta, target),
    do: File.read(Path.join(target, ".backplane-install")) == {:ok, custom_marker(meta)}

  defp custom_marker(meta), do: Enum.join(meta.target_parts, "/")

  defp recorded_target(meta, opts), do: List.first(recorded_targets(meta, opts))

  defp recorded_targets(meta, opts) do
    case File.read(target_record(meta, opts)) do
      {:ok, contents} ->
        Enum.filter(String.split(contents, "\n", trim: true), fn target ->
          match?({:ok, _}, Directories.resolve(Path.dirname(target), home_dir(opts))) and
            check_custom_target(meta, target) == :ok
        end)

      {:error, _reason} ->
        []
    end
  end

  defp record_target(meta, target, opts) do
    write_targets(meta, [target | List.delete(recorded_targets(meta, opts), target)], opts)
  end

  defp write_targets(meta, [], opts), do: File.rm(target_record(meta, opts))

  defp write_targets(meta, targets, opts) do
    record = target_record(meta, opts)
    tmp = record <> ".#{System.unique_integer([:positive])}"

    with :ok <- File.mkdir_p(Path.dirname(record)),
         :ok <- File.write(tmp, Enum.join(targets, "\n"), [:exclusive]),
         :ok <- File.rename(tmp, record) do
      :ok
    else
      error ->
        _ = File.rm(tmp)
        error
    end
  end

  defp forget_target(meta, target, opts) do
    targets = recorded_targets(meta, opts)
    if target in targets, do: write_targets(meta, List.delete(targets, target), opts), else: :ok
  end

  defp target_record(meta, opts) do
    Path.join([
      data_dir(opts, home_dir(opts)),
      "plugins",
      ".#{Enum.join(meta.target_parts, "-")}.target"
    ])
  end

  defp default_base(%{mode: :marketplace}, home_dir, opts), do: data_dir(opts, home_dir)
  defp default_base(_runtime_meta, home_dir, _opts), do: home_dir

  defp target_name(_plugin_meta, %{mode: :cursor_config, target_parts: parts}),
    do: List.last(parts)

  defp target_name(_plugin_meta, %{mode: :marketplace, target_parts: parts}), do: List.last(parts)
  defp target_name(plugin_meta, _runtime_meta), do: plugin_meta.name

  defp data_dir(opts, home_dir) do
    case opt(opts, :data_dir) do
      dir when is_binary(dir) and dir != "" -> Path.expand(dir, home_dir)
      _dir -> Path.join([home_dir, ".local", "share", "backplane"])
    end
  end

  defp home_dir(opts) do
    opt(opts, :home_dir) ||
      Application.get_env(:backplane_host_agent, :home_dir) ||
      System.user_home!()
  end

  defp validate_target_path(path, home_dir, plugin_name) do
    expanded_path = Path.expand(path)
    expanded_home = Path.expand(home_dir)

    cond do
      Path.basename(expanded_path) != plugin_name ->
        {:error, {:invalid_target, expanded_path}}

      not under_path?(expanded_path, expanded_home) ->
        {:error, {:target_outside_home, expanded_path}}

      true ->
        with {:ok, _parent} <- Directories.resolve(Path.dirname(expanded_path), expanded_home) do
          :ok
        end
    end
  end

  defp under_path?(path, root) do
    path == root || String.starts_with?(path, root <> "/")
  end

  defp install_files(
         plugin_meta,
         %{mode: :marketplace} = runtime_meta,
         source,
         target,
         force?,
         opts
       ) do
    home = home_dir(opts)
    data = data_dir(opts, home)
    client = Path.join([data, "bin", @hook_client_name])

    with :ok <- validate_data_dir(data, home),
         {:ok, url} <- host_agent_url(opts),
         :ok <- ensure_marketplace_target(runtime_meta, target),
         substitutions = %{
           "__HOOK_CLIENT__" => shell_quote(client),
           "__HOST_AGENT_URL__" => url
         },
         :ok <- install_hook_client(source, client, url) do
      replace_dir(plugin_meta.name, source, target, force?, &render_tree(&1, substitutions))
    end
  end

  defp install_files(_plugin_meta, %{mode: :cursor_config}, source, target, _force?, opts) do
    home = home_dir(opts)
    data = data_dir(opts, home)
    client = Path.join([data, "bin", @hook_client_name])

    with :ok <- validate_data_dir(data, home),
         {:ok, url} <- host_agent_url(opts),
         substitutions = %{
           "__HOOK_CLIENT__" => shell_quote(client),
           "__HOST_AGENT_URL__" => url
         },
         {:ok, hooks} <- render_template(source, "hooks.json", substitutions),
         {:ok, mcp} <- render_template(source, "mcp.json", substitutions),
         :ok <- CursorConfig.install(Path.dirname(target), hooks, mcp) do
      install_hook_client(source, client, url)
    end
  end

  defp install_files(
         plugin_meta,
         %{target_parts: [".hermes" | _]} = runtime_meta,
         source,
         target,
         force?,
         _opts
       ) do
    parent = Path.dirname(target)

    staging = Path.join(parent, ".#{plugin_meta.name}.install-#{random_suffix()}")

    with :ok <- File.mkdir_p(parent),
         :ok <- check_custom_target(runtime_meta, target),
         :ok <- ensure_replace_allowed(target, force?),
         :ok <- File.mkdir(staging) do
      try do
        with :ok <- stage_existing(target, staging),
             :ok <- check_hermes_files(staging, runtime_meta),
             :ok <- copy_hermes_files(source, staging, runtime_meta),
             :ok <-
               File.write(Path.join(staging, ".backplane-install"), custom_marker(runtime_meta)) do
          swap_hermes_install(staging, target)
        end
      after
        File.rm_rf(staging)
      end
    end
  end

  defp install_files(plugin_meta, runtime_meta, source, target, force?, opts) do
    custom? = custom_target?(runtime_meta, target, opts)

    replace_dir(plugin_meta.name, source, target, force?, fn staging ->
      with :ok <- copy_shared_files(staging, source, runtime_meta) do
        if custom?,
          do: File.write(Path.join(staging, ".backplane-install"), custom_marker(runtime_meta)),
          else: :ok
      end
    end)
  end

  # Never replace or remove a directory that is not our marketplace.
  defp ensure_marketplace_target(%{marketplace_file: file}, target) do
    if File.exists?(target) do
      with {:ok, json} <- File.read(Path.join(target, file)),
           {:ok, %{"name" => "backplane-local"}} <- Formata.JSON.decode(json) do
        :ok
      else
        _other -> {:error, :unexpected_target_contents}
      end
    else
      :ok
    end
  end

  defp remove_runtime(%{mode: :cursor_config}, target, _opts),
    do: CursorConfig.remove(Path.dirname(target))

  defp remove_runtime(%{mode: :marketplace} = meta, target, _opts) do
    with :ok <- ensure_marketplace_target(meta, target), do: remove_existing(target)
  end

  defp remove_runtime(_runtime_meta, target, _opts), do: remove_existing(target)

  defp render_template(source, file, substitutions) do
    path = Path.join(source, file)

    with {:ok, contents} <- File.read(path),
         {:ok, doc} <-
           contents
           |> substitute(substitutions, &json_escape/1)
           |> Formata.JSON.decode(objects: :ordered_objects) do
      {:ok, doc}
    else
      _error -> {:error, {:invalid_json, path}}
    end
  end

  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  defp validate_data_dir(data, home) do
    if under_path?(Path.expand(data), Path.expand(home)),
      do: :ok,
      else: {:error, {:target_outside_home, Path.expand(data)}}
  end

  # Replaces placeholders in every rendered `.json` file under `dir`.
  defp render_tree(dir, substitutions) do
    # fold_files treats `dir` literally (Path.wildcard would interpret `\`, `{`, `[`).
    dir
    |> String.to_charlist()
    |> :filelib.fold_files(~c".*\\.json$", true, &[List.to_string(&1) | &2], [])
    |> Enum.reduce_while(:ok, fn path, :ok ->
      case File.write(path, substitute(File.read!(path), substitutions, &json_escape/1)) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:file_error, reason, path}}}
      end
    end)
  end

  defp substitute(contents, substitutions, escape) do
    Enum.reduce(substitutions, contents, fn {placeholder, value}, acc ->
      String.replace(acc, placeholder, escape.(value))
    end)
  end

  defp json_escape(value), do: value |> Formata.JSON.encode!() |> String.slice(1..-2//1)

  # The shared hook client lives next to the runtime package directories.
  defp install_hook_client(source_path, client, url) do
    template = Path.join([Path.dirname(source_path), "shared", "bin", @hook_client_name])
    staging = client <> ".install-#{System.unique_integer([:positive])}"

    with {:ok, contents} <- File.read(template),
         :ok <- File.mkdir_p(Path.dirname(client)),
         :ok <-
           File.write(staging, String.replace(contents, "__HOST_AGENT_URL__", url)),
         :ok <- File.chmod(staging, 0o755),
         :ok <- File.rename(staging, client) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(staging)
        {:error, {:file_error, reason, template}}
    end
  end

  # Removes the shared hook client once no other hook-client runtime is installed.
  defp cleanup_hook_client(plugin_meta, %{uses_hook_client: true}, opts) do
    home = home_dir(opts)

    if Enum.any?(hook_client_runtimes(plugin_meta, opts), fn {_name, meta} ->
         runtime_installed?(plugin_meta, meta, opts)
       end) do
      :ok
    else
      remove_existing(Path.join([data_dir(opts, home), "bin", @hook_client_name]))
    end
  end

  defp cleanup_hook_client(_plugin_meta, _runtime_meta, _opts), do: :ok

  defp hook_client_runtimes(plugin_meta, opts) do
    plugin_meta.runtimes
    |> Map.merge(extra_runtimes(opts))
    |> Map.filter(fn {_name, meta} -> Map.get(meta, :uses_hook_client, false) end)
  end

  # Test hook: atom key only, so MCP callers' string-keyed args cannot inject runtimes.
  defp extra_runtimes(opts) do
    case Map.get(opts, :extra_runtimes) do
      extra when is_map(extra) -> extra
      _other -> %{}
    end
  end

  defp runtime_installed?(plugin_meta, runtime_meta, opts) do
    mode = Map.get(runtime_meta, :mode)
    opts = opts |> Map.delete(:target_path) |> Map.delete("target_path")

    case target_path(plugin_meta, runtime_meta, opts) do
      {:ok, path} when mode == :cursor_config -> CursorConfig.installed?(Path.dirname(path))
      {:ok, path} -> File.dir?(path)
      _error -> false
    end
  end

  defp host_agent_url(opts) do
    url =
      (opt(opts, :host_agent_url) || Application.get_env(:backplane_host_agent, :host_agent_url) ||
         configured_host_agent_url() || @default_host_agent_url)
      |> to_string()
      |> String.trim_trailing("/")

    with false <- Regex.match?(~r/["'\\$`\s[:cntrl:]]/u, url),
         {:ok, %URI{scheme: scheme, host: host}} when scheme in ["http", "https"] <- URI.new(url),
         true <- is_binary(host) and host != "" do
      {:ok, url}
    else
      _other -> {:error, :invalid_host_agent_url}
    end
  end

  defp configured_host_agent_url do
    case Backplane.HostAgent.Config.load_default() do
      {:ok, %{http_bind: bind, http_port: port}} when is_integer(port) and port > 0 ->
        "http://#{bind}:#{port}"

      _other ->
        nil
    end
  end

  defp replace_dir(plugin_name, source_path, target_path, force?, prepare) do
    parent = Path.dirname(target_path)
    staging = Path.join(parent, ".#{plugin_name}.install-#{System.unique_integer([:positive])}")

    result =
      with :ok <- File.mkdir_p(parent),
           :ok <- ensure_replace_allowed(target_path, force?),
           {:ok, _copied} <- File.cp_r(source_path, staging),
           :ok <- prepare.(staging),
           :ok <- remove_existing(target_path),
           :ok <- File.rename(staging, target_path) do
        :ok
      else
        {:error, reason, file} -> {:error, {:file_error, reason, file}}
        {:error, reason} -> {:error, reason}
      end

    if result != :ok do
      _ = File.rm_rf(staging)
    end

    result
  end

  defp ensure_replace_allowed(target_path, false) do
    if File.exists?(target_path), do: {:error, {:already_installed, target_path}}, else: :ok
  end

  defp ensure_replace_allowed(_target_path, true), do: :ok

  defp remove_existing(target_path) do
    case File.rm_rf(target_path) do
      {:ok, _removed} -> :ok
      {:error, reason, file} -> {:error, {:file_error, reason, file}}
    end
  end

  defp status_map(plugin, runtime, source_path, target_path, plugin_meta, runtime_meta, opts) do
    {installed, valid} = install_state(runtime_meta, target_path, opts)

    status = %{
      "plugin" => plugin,
      "runtime" => runtime,
      "name" => plugin_meta.name,
      "installed" => installed,
      "valid" => valid,
      "source_path" => source_path,
      "target_path" => target_path
    }

    if runtime == "hermes" do
      Map.merge(status, %{
        "repair_supported" =>
          not installed or valid or existing_hermes_target(target_path, runtime_meta) == :ok,
        "missing_files" => if(installed, do: missing_files(target_path, runtime_meta), else: [])
      })
    else
      status
    end
  end

  defp install_state(%{mode: :cursor_config}, target_path, _opts) do
    directory = Path.dirname(target_path)
    {CursorConfig.installed?(directory), CursorConfig.valid?(directory)}
  end

  defp install_state(%{target_parts: [".hermes" | _]} = runtime_meta, target_path, _opts) do
    installed = match?({:ok, %{type: :directory}}, File.lstat(target_path))
    {installed, installed and missing_files(target_path, runtime_meta) == []}
  end

  defp install_state(runtime_meta, target_path, _opts),
    do: {File.dir?(target_path), installed_valid?(target_path, runtime_meta)}

  # Client-side commands for the action just taken (the installer never runs
  # other CLIs): install steps after install, uninstall steps after remove, and
  # none for a plain status read.
  defp put_steps(status, runtime_meta, target_path, key) do
    case Map.fetch(runtime_meta, key) do
      {:ok, steps} ->
        Map.put(
          status,
          "next_steps",
          Enum.map(steps, &String.replace(&1, "{target}", shell_path(target_path)))
        )

      :error ->
        status
    end
  end

  defp shell_path(path) do
    if Regex.match?(~r/[^a-zA-Z0-9_\/.\-]/, path), do: shell_quote(path), else: path
  end

  defp installed_valid?(target_path, %{required_files: required_files} = runtime_meta) do
    installed_files = required_files ++ Enum.map(shared_files(runtime_meta), &elem(&1, 1))

    File.dir?(target_path) &&
      Enum.all?(installed_files, &File.regular?(Path.join(target_path, &1)))
  end

  defp hermes_files(source, runtime_meta) do
    Enum.map(runtime_meta.required_files, &{Path.join(source, &1), &1}) ++
      Enum.map(shared_files(runtime_meta), fn {from, to} ->
        {Path.join(Path.dirname(source), from), to}
      end)
  end

  defp missing_files(target, runtime_meta) do
    (runtime_meta.required_files ++ Enum.map(shared_files(runtime_meta), &elem(&1, 1)))
    |> Enum.reject(&match?({:ok, %{type: :regular}}, File.lstat(Path.join(target, &1))))
  end

  defp existing_hermes_target(target, runtime_meta) do
    with {:ok, %{type: :directory}} <- File.lstat(target),
         :ok <- check_hermes_files(target, runtime_meta) do
      if managed_custom_target?(runtime_meta, target) or legacy_hermes_target?(target),
        do: :ok,
        else: {:error, :unexpected_target_contents}
    else
      {:error, :enoent} -> {:error, :not_installed}
      {:error, _} = error -> error
      _ -> {:error, :invalid_install_directory}
    end
  end

  defp legacy_hermes_target?(target) do
    with {:ok, %{type: :regular}} <- File.lstat(Path.join(target, "plugin.yaml")),
         {:ok, contents} <- File.read(Path.join(target, "plugin.yaml")),
         {:ok, %{"name" => "backplane-memory"}} <- Formata.decode(contents, :yaml) do
      true
    else
      _ -> false
    end
  end

  defp check_hermes_files(target, runtime_meta) do
    files =
      runtime_meta.required_files ++
        Enum.map(shared_files(runtime_meta), &elem(&1, 1)) ++
        [".backplane-install"]

    Enum.reduce_while(files, :ok, fn file, :ok ->
      case File.lstat(Path.join(target, file)) do
        {:ok, %{type: :regular}} -> {:cont, :ok}
        {:error, :enoent} -> {:cont, :ok}
        _ -> {:halt, {:error, {:unsafe_repair_target, file}}}
      end
    end)
  end

  defp restore_missing_files(source, target, runtime_meta) do
    Enum.reduce_while(hermes_files(source, runtime_meta), :ok, fn {from, file}, :ok ->
      case File.lstat(Path.join(target, file)) do
        {:ok, %{type: :regular}} ->
          {:cont, :ok}

        {:error, :enoent} ->
          with {:ok, contents} <- File.read(from),
               :ok <- File.write(Path.join(target, file), contents, [:exclusive]) do
            {:cont, :ok}
          else
            {:error, reason} -> {:halt, {:error, {:file_error, reason, file}}}
          end

        _ ->
          {:halt, {:error, {:unsafe_repair_target, file}}}
      end
    end)
  end

  defp copy_hermes_files(source, target, runtime_meta) do
    Enum.reduce_while(hermes_files(source, runtime_meta), :ok, fn {from, file}, :ok ->
      case File.cp(from, Path.join(target, file)) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:file_error, reason, file}}}
      end
    end)
  end

  defp stage_existing(target, staging) do
    if File.dir?(target) do
      case File.cp_r(target, staging) do
        {:ok, _} -> :ok
        {:error, reason, file} -> {:error, {:file_error, reason, file}}
      end
    else
      :ok
    end
  end

  defp random_suffix, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  defp swap_hermes_install(staging, target) do
    if File.exists?(target) do
      backup = target <> ".previous-#{random_suffix()}"

      with :ok <- File.rename(target, backup) do
        case File.rename(staging, target) do
          :ok ->
            remove_existing(backup)

          {:error, reason} ->
            case File.rename(backup, target) do
              :ok -> {:error, reason}
              {:error, rollback} -> {:error, {:install_rollback_failed, reason, rollback}}
            end
        end
      end
    else
      File.rename(staging, target)
    end
  end

  defp opt(map, key) do
    Map.get(map, Atom.to_string(key), Map.get(map, key))
  end

  defp parse_bool(nil, default), do: default
  defp parse_bool(value, _default) when is_boolean(value), do: value
  defp parse_bool("true", _default), do: true
  defp parse_bool("false", _default), do: false
  defp parse_bool(_value, default), do: default
end
