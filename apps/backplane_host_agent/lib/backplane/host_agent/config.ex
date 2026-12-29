defmodule Backplane.HostAgent.Config do
  @moduledoc """
  Loads host agent configuration from TOML or YAML.

  Uses an existing `~/.config/backplane/host_agent.toml`, otherwise
  `~/.config/backplane/host_agent.yaml`.
  Override with the `BACKPLANE_HOST_AGENT_CONFIG` env var, the
  `:backplane_host_agent` application's `:config_path`, or an explicit path
  passed to `load/1`.
  """

  @default_http_port 4222
  @default_skills_path "~/.agents/skills"

  @derive {Inspect, except: [:token, :shell_history]}
  defstruct [
    :host_id,
    :source_path,
    :machine_name,
    :hub_url,
    :socket_url,
    :token,
    :manifest_path,
    :work_dir,
    :memory,
    :capture,
    :shell_history,
    :telemetry,
    :diagnostics,
    :skill_directory_override,
    capture_spool_overrides: [],
    wire_format: "json_v2",
    interval_ms: 60_000,
    targets: [],
    http_bind: "127.0.0.1",
    http_port: @default_http_port,
    cdp: %{}
  ]

  @socket_path "/host-agent/socket/websocket"
  @default_filename "host_agent.yaml"

  @doc "Resolves an existing global TOML config, falling back to the global YAML path."
  def default_path do
    directory = Path.join(config_home(), "backplane")
    toml = Path.join(directory, "host_agent.toml")
    if File.regular?(toml), do: toml, else: Path.join(directory, @default_filename)
  end

  @doc "Returns a sample TOML config body."
  def sample_toml(opts \\ []) do
    work_dir = Keyword.get(opts, :work_dir, default_work_dir())

    sample = %{
      "agent" => %{
        "host_id" => Keyword.get(opts, :host_id, "REPLACE_WITH_AGENT_ID"),
        "machine_name" => Keyword.get(opts, :machine_name, hostname()),
        "hub_url" => Keyword.get(opts, :hub_url, "http://localhost:4220"),
        "wire_format" => Keyword.get(opts, :wire_format, "etf_v1"),
        "token" => "REPLACE_WITH_AUTH_TOKEN",
        "work_dir" => work_dir,
        "manifest_path" =>
          Keyword.get(opts, :manifest_path, Path.join(work_dir, "manifest.json")),
        "interval_ms" => 60_000,
        "http_bind" => "127.0.0.1",
        "http_port" => @default_http_port
      },
      "shell_history" => %{"enabled" => false, "sync" => false},
      "capture" => %{
        "enabled" => true,
        "collectors" => %{"enabled" => false}
      },
      "targets" => [
        %{
          "name" => "agents",
          "runtime" => "agent-skills",
          "path" => @default_skills_path,
          "enabled" => true
        }
      ]
    }

    {:ok, bytes} = Formata.encode(sample, :toml)

    bytes <>
      """

      # Optional local Chrome DevTools configuration.
      # Uncomment the settings to override the corresponding CDP environment variables.
      # [cdp]
      # enabled = true
      # port = 9222
      # artifact_dir = "./artifacts"
      # upload_dir = "./uploads"
      """
  end

  @doc "Returns a sample YAML config body."
  def sample_yaml(opts \\ []) do
    host_id = Keyword.get(opts, :host_id, "REPLACE_WITH_AGENT_ID")
    machine_name = Keyword.get(opts, :machine_name, hostname())
    hub_url = Keyword.get(opts, :hub_url, "http://localhost:4220")
    work_dir = Keyword.get(opts, :work_dir, default_work_dir())
    manifest_path = Keyword.get(opts, :manifest_path, Path.join(work_dir, "manifest.json"))

    """
    # Backplane host agent configuration
    agent:
      host_id: #{host_id}
      machine_name: #{machine_name}
      hub_url: #{hub_url}
      wire_format: #{Keyword.get(opts, :wire_format, "etf_v1")}
      token: REPLACE_WITH_AUTH_TOKEN
      interval_ms: 60000
      manifest_path: #{manifest_path}
      work_dir: #{work_dir}

      # Local Memory HTTP API. Bind 127.0.0.1 and set http_port to expose
      # /memory/:agent_id/mcp and /memory/:agent_id/call/:method to processes
      # on this host. Set http_port to 0 to disable.
      http_bind: 127.0.0.1
      http_port: #{@default_http_port}

    shell_history:
      enabled: false
      sync: false
      # account: your-local-account

    memory:
      enabled: true
      db_path: #{Path.join(work_dir, "memory/host_agent_memory.db")}
      sync_interval_ms: 5000
      sync_batch_size: 50

    capture:
      enabled: true
      db_path: #{Path.join(work_dir, "memory/capture_spool.db")}
      # Optional: name of an environment variable containing a Base64-encoded
      # 32-byte AES-256-GCM key. The key itself never belongs in this file.
      # encryption_key_env: BACKPLANE_CAPTURE_SPOOL_KEY
      upload_interval_ms: 5000
      batch_size: 100
      batch_bytes: 524288
      spool_max_bytes: 67108864
      spool_max_age_days: 30
      retry_base_ms: 1000
      retry_max_ms: 300000
      compaction_batch_size: 100
      # Host collectors snapshot git repositories, docker containers, services
      # and host info. Enable these snapshots explicitly, independently of capture.
      collectors:
        enabled: false
        interval_ms: 900000
        initial_delay_ms: 60000
        git:
          enabled: true
          # roots: [~]   # defaults to the home directory
          max_depth: 4
          max_repos: 500
        docker:
          enabled: true
        services:
          enabled: true
        host:
          enabled: true

    telemetry:
      enabled: true
      dir: #{Path.join(work_dir, "telemetry")}
      sync_interval_ms: 10000
      sync_batch_size: 100
      retention_days: 14

    diagnostics:
      enabled: false
      delivery_enabled: true
      # Source registration also requires a matching registration on Backplane.
      # sources:
      #   - id: sigma-local
      #     application: sigma
      #     repository: gsmlg-opt/sigma
      #     token_env: BACKPLANE_SIGMA_DIAGNOSTICS_TOKEN

    targets:
      - name: agents
        runtime: agent-skills
        path: #{@default_skills_path}
        enabled: true
    """
  end

  @doc """
  Loads config from `path`. Returns `{:ok, %Config{}}` or
  `{:error, reason}`.
  """
  def load(path) do
    with {:ok, raw} <- read_config(path, format(path)), do: from_document(raw, path)
  end

  @doc false
  def from_document(raw, path) when is_map(raw) do
    with {:ok, history} <- parse_history(raw["shell_history"]),
         {:ok, cdp} <- parse_cdp(Map.fetch(raw, "cdp"), path),
         {:ok, config} <- parse_config(raw, format(path)),
         wire_format = Map.get(raw["agent"] || %{}, "wire_format", "json_v2"),
         {:ok, url, _vsn} <- socket_version(config.socket_url, wire_format) do
      {:ok,
       %{
         config
         | cdp: cdp,
           shell_history: history,
           socket_url: url,
           wire_format: wire_format,
           source_path: Path.expand(path)
       }}
    end
  end

  @doc """
  Loads from the resolved path: `BACKPLANE_HOST_AGENT_CONFIG`, then the
  `:backplane_host_agent` application's `:config_path`, then `default_path/0`.

  Returns:
    * `{:ok, %Config{}}` — config loaded
    * `{:error, {:missing, path}}` — config file does not exist
    * `{:error, reason}` — parse/read failure
  """
  def load_default do
    path = resolved_path()

    case File.exists?(path) do
      true -> load(path)
      false -> {:error, {:missing, path}}
    end
  end

  @doc "Resolves an absolute config path from the env var, application config, or global default."
  def resolved_path do
    [
      System.get_env("BACKPLANE_HOST_AGENT_CONFIG"),
      Application.get_env(:backplane_host_agent, :config_path),
      default_path()
    ]
    |> Enum.find(&(&1 not in [nil, ""]))
    |> Path.expand()
  end

  @doc """
  Writes a sample config file at `path` if it does not already exist.

  Returns `:ok` on write, `{:ok, :exists}` if already present.
  """
  def write_sample(path, opts \\ []) do
    if File.exists?(path) do
      {:ok, :exists}
    else
      File.mkdir_p!(Path.dirname(path))
      sample = if format(path) == :toml, do: sample_toml(opts), else: sample_yaml(opts)
      File.write!(path, sample)
      :ok
    end
  end

  @doc false
  def format(path), do: if(String.downcase(Path.extname(path)) == ".toml", do: :toml, else: :yaml)

  defp read_config(path, format) do
    with {:ok, bytes} <- File.read(path),
         {:ok, raw} <- decode_config(bytes, format) do
      if is_map(raw), do: {:ok, raw}, else: {:error, :invalid_yaml}
    end
  end

  defp decode_config(bytes, :yaml), do: Formata.decode(bytes, :yaml)

  defp decode_config(bytes, :toml) do
    case Formata.decode(bytes, :toml) do
      {:ok, raw} when is_map(raw) -> {:ok, raw}
      _ -> {:error, :invalid_toml}
    end
  end

  defp parse_config(raw, :yaml), do: {:ok, parse(raw)}

  defp parse_config(raw, :toml) do
    {:ok, parse(raw)}
  rescue
    _error -> {:error, :invalid_toml_config}
  end

  defp parse_history(nil), do: {:ok, %{enabled: false}}
  defp parse_history(%{"enabled" => false}), do: {:ok, %{enabled: false}}

  defp parse_history(%{"enabled" => true, "account" => account} = raw) do
    sync = Map.get(raw, "sync", false)
    days = Map.get(raw, "retention_days", 90)
    max_entries = Map.get(raw, "max_entries", 100_000)
    excluded = Map.get(raw, "exclude_dirs", [])
    commands = Map.get(raw, "exclude_commands", [])
    agent = Map.get(raw, "agent_search", false)

    if Backplane.ShellHistoryPolicy.identifier?(account) and is_boolean(sync) and
         is_boolean(agent) and days in 1..3650 and max_entries in 1..1_000_000 and
         is_list(excluded) and is_list(commands) and
         Enum.all?(excluded ++ commands, &(is_binary(&1) and String.trim(&1) != "")) do
      {:ok,
       %{
         enabled: true,
         account: account,
         sync: sync,
         agent_search: agent,
         retention_days: days,
         max_entries: max_entries,
         exclude_dirs: Enum.map(excluded, &Path.expand/1),
         exclude_commands: commands
       }}
    else
      {:error, :invalid_shell_history_config}
    end
  end

  defp parse_history(_), do: {:error, :invalid_shell_history_config}

  defp parse_cdp(:error, _path), do: {:ok, %{}}

  defp parse_cdp({:ok, raw}, path) when is_map(raw) do
    base = path |> Path.expand() |> Path.dirname()

    Enum.reduce_while([:enabled, :port, :artifact_dir, :upload_dir], {:ok, %{}}, fn field,
                                                                                    {:ok, config} ->
      case Map.fetch(raw, Atom.to_string(field)) do
        :error ->
          {:cont, {:ok, config}}

        {:ok, value} ->
          case cdp_value(field, value, base) do
            {:ok, value} -> {:cont, {:ok, Map.put(config, field, value)}}
            :error -> {:halt, {:error, {:invalid_cdp, field}}}
          end
      end
    end)
  end

  defp parse_cdp(_section, _path), do: {:error, {:invalid_cdp, :section}}

  defp cdp_value(:enabled, value, _base) when is_boolean(value), do: {:ok, value}

  defp cdp_value(:port, value, _base) when is_integer(value) and value in 1..65_535,
    do: {:ok, value}

  defp cdp_value(field, value, base)
       when field in [:artifact_dir, :upload_dir] and is_binary(value) do
    if String.trim(value) == "", do: :error, else: {:ok, Path.expand(value, base)}
  end

  defp cdp_value(_field, _value, _base), do: :error

  defp parse(raw) do
    agent = raw["agent"] || %{}
    hub_url = trim_trailing_slash(agent["hub_url"])
    host_id = agent["host_id"]
    work_dir = expand_path(agent["work_dir"])
    http_port = parse_port(agent["http_port"])
    capture = parse_capture(raw["capture"], work_dir, http_port)
    memory = parse_memory(raw["memory"], work_dir, http_port)

    %__MODULE__{
      host_id: host_id,
      machine_name: agent["machine_name"],
      hub_url: hub_url,
      socket_url: socket_url(hub_url, host_id),
      token: agent["token"],
      interval_ms: agent["interval_ms"] || 60_000,
      manifest_path: expand_path(agent["manifest_path"]),
      work_dir: work_dir,
      http_bind: agent["http_bind"] || "127.0.0.1",
      http_port: http_port,
      memory: memory,
      capture: capture,
      capture_spool_overrides: capture_spool_overrides(raw["capture"]),
      telemetry: parse_telemetry(raw["telemetry"], work_dir),
      diagnostics:
        parse_diagnostics(raw["diagnostics"], work_dir, [memory.db_path, capture.db_path]),
      targets: parse_targets(raw["targets"])
    }
  end

  defp parse_port(nil), do: @default_http_port
  defp parse_port(port) when is_integer(port) and port >= 0, do: port
  defp parse_port(_), do: nil

  defp parse_diagnostics(raw, work_dir, reserved_paths) when is_map(raw) do
    default_path = Path.join(work_dir || default_work_dir(), "diagnostics/events.db")
    path = expand_path(raw["db_path"] || default_path)

    %{
      enabled: raw["enabled"] == true and is_binary(path) and path not in reserved_paths,
      delivery_enabled: raw["delivery_enabled"] != false,
      path: path,
      max_bytes: parse_positive_int(raw["spool_max_bytes"], 256 * 1024 * 1024),
      source_max_bytes: parse_positive_int(raw["source_max_bytes"], 64 * 1024 * 1024),
      disk_max_bytes: parse_positive_int(raw["disk_max_bytes"], 256 * 1024 * 1024),
      max_age_seconds: parse_positive_int(raw["spool_max_age_seconds"], 7 * 86_400),
      interval_ms: parse_positive_int(raw["upload_interval_ms"], 1_000),
      collector_targets: if(is_list(raw["targets"]), do: Enum.take(raw["targets"], 32), else: []),
      docker_socket: expand_path(raw["docker_socket"]),
      sources: Backplane.HostAgent.Diagnostics.Sources.parse(raw["sources"])
    }
  end

  defp parse_diagnostics(_raw, _work_dir, _reserved_paths), do: %{enabled: false}

  defp parse_targets(targets) when is_list(targets) do
    Enum.map(targets, fn target ->
      %{
        name: target["name"],
        runtime: target["runtime"],
        path: expand_path(target["path"]),
        enabled: target["enabled"] != false
      }
    end)
  end

  defp parse_targets(nil) do
    [
      %{
        name: "agents",
        runtime: "agent-skills",
        path: expand_path(@default_skills_path),
        enabled: true
      }
    ]
  end

  defp parse_targets(_targets), do: []

  defp parse_memory(raw, work_dir, http_port) do
    raw = if is_map(raw), do: raw, else: %{}

    %{
      enabled: parse_bool(raw["enabled"], memory_enabled_by_default?(http_port)),
      db_path: expand_path(raw["db_path"] || default_memory_db_path(work_dir)),
      sync_interval_ms: parse_positive_int(raw["sync_interval_ms"], 5_000),
      sync_batch_size: parse_positive_int(raw["sync_batch_size"], 50)
    }
  end

  defp memory_enabled_by_default?(port) when is_integer(port) and port > 0, do: true
  defp memory_enabled_by_default?(_port), do: false

  defp default_memory_db_path(work_dir) do
    base_dir = work_dir || default_work_dir()
    Path.join(base_dir, "memory/host_agent_memory.db")
  end

  defp capture_spool_overrides(raw) when is_map(raw) do
    Enum.filter([:spool_max_bytes, :spool_max_age_days], fn key ->
      parse_positive_int(raw[Atom.to_string(key)], nil) != nil
    end)
  end

  defp capture_spool_overrides(_), do: []

  defp parse_capture(raw, work_dir, http_port) do
    raw = if is_map(raw), do: raw, else: %{}
    retry_base_ms = parse_positive_int(raw["retry_base_ms"], 1_000)
    retry_max_ms = max(parse_positive_int(raw["retry_max_ms"], 300_000), retry_base_ms)

    enabled = parse_bool(raw["enabled"], memory_enabled_by_default?(http_port))
    db_path = parse_capture_db_path(raw["db_path"], work_dir)

    %{
      enabled: enabled,
      db_path: db_path,
      encryption_key_env: parse_non_empty_string(raw["encryption_key_env"], nil),
      upload_interval_ms: parse_positive_int(raw["upload_interval_ms"], 5_000),
      batch_size: parse_bounded_positive_int(raw["batch_size"], 100, 100),
      batch_bytes: parse_bounded_positive_int(raw["batch_bytes"], 512 * 1024, 512 * 1024),
      spool_max_bytes: parse_positive_int(raw["spool_max_bytes"], 64 * 1024 * 1024),
      spool_max_age_days: parse_positive_int(raw["spool_max_age_days"], 30),
      retry_base_ms: retry_base_ms,
      retry_max_ms: retry_max_ms,
      compaction_batch_size: parse_positive_int(raw["compaction_batch_size"], 100),
      collectors: parse_collectors(raw["collectors"], db_path)
    }
  end

  defp parse_collectors(raw, db_path) do
    raw = if is_map(raw), do: raw, else: %{}
    git = if is_map(raw["git"]), do: raw["git"], else: %{}

    %{
      enabled: parse_bool(raw["enabled"], false),
      interval_ms: parse_positive_int(raw["interval_ms"], 900_000),
      initial_delay_ms: parse_positive_int(raw["initial_delay_ms"], 60_000),
      state_path: Path.join(Path.dirname(db_path), "collector_state.json"),
      git: %{
        enabled: parse_bool(git["enabled"], true),
        roots: parse_roots(git["roots"]),
        max_depth: parse_positive_int(git["max_depth"], 4),
        max_repos: parse_positive_int(git["max_repos"], 500)
      },
      docker: %{enabled: parse_section_enabled(raw["docker"])},
      services: %{enabled: parse_section_enabled(raw["services"])},
      host: %{enabled: parse_section_enabled(raw["host"])}
    }
  end

  defp parse_section_enabled(%{} = section), do: parse_bool(section["enabled"], true)
  defp parse_section_enabled(_section), do: true

  # A list of roots or a single root string; the home directory is only resolved
  # when no usable root is configured.
  defp parse_roots(root) when is_binary(root), do: parse_roots([root])

  defp parse_roots(roots) when is_list(roots) do
    case for(root <- roots, is_binary(root), String.trim(root) != "", do: Path.expand(root)) do
      [] -> [System.user_home!()]
      expanded -> expanded
    end
  end

  defp parse_roots(_roots), do: [System.user_home!()]

  defp parse_capture_db_path(path, work_dir) do
    case parse_non_empty_string(path, nil) do
      nil -> Path.join(work_dir || default_work_dir(), "memory/capture_spool.db")
      path -> expand_path(path)
    end
  end

  defp parse_bool(nil, default), do: default
  defp parse_bool(value, _default) when is_boolean(value), do: value
  defp parse_bool("true", _default), do: true
  defp parse_bool("false", _default), do: false
  defp parse_bool(_value, default), do: default

  defp parse_positive_int(value, _default) when is_integer(value) and value > 0, do: value
  defp parse_positive_int(_value, default), do: default

  defp parse_bounded_positive_int(value, _default, maximum)
       when is_integer(value) and value > 0,
       do: min(value, maximum)

  defp parse_bounded_positive_int(_value, default, _maximum), do: default

  defp parse_non_empty_string(value, default) when is_binary(value) do
    case String.trim(value) do
      "" -> default
      trimmed -> trimmed
    end
  end

  defp parse_non_empty_string(_value, default), do: default

  defp parse_telemetry(raw, work_dir) do
    raw = if is_map(raw), do: raw, else: %{}

    %{
      enabled: parse_bool(raw["enabled"], true),
      dir: expand_path(raw["dir"] || default_telemetry_dir(work_dir)),
      sync_interval_ms: parse_positive_int(raw["sync_interval_ms"], 10_000),
      sync_batch_size: parse_positive_int(raw["sync_batch_size"], 100),
      retention_days: parse_positive_int(raw["retention_days"], 14)
    }
  end

  defp default_telemetry_dir(work_dir) do
    base_dir = work_dir || default_work_dir()
    Path.join(base_dir, "telemetry")
  end

  defp expand_path(path) when is_binary(path), do: Path.expand(path)
  defp expand_path(path), do: path

  defp trim_trailing_slash(nil), do: nil
  defp trim_trailing_slash(url), do: String.trim_trailing(url, "/")

  defp socket_url(url, host_id) when is_binary(url) do
    uri = URI.parse(url)

    if uri.scheme in ["http", "https"] and is_binary(uri.host) do
      params =
        URI.query_decoder(uri.query || "") |> Enum.reject(fn {key, _} -> key == "host_id" end)

      params =
        if is_binary(host_id) and host_id != "",
          do: params ++ [{"host_id", host_id}],
          else: params

      path = String.trim_trailing(uri.path || "", "/") <> @socket_path

      %{
        uri
        | scheme: if(uri.scheme == "https", do: "wss", else: "ws"),
          path: path,
          query: query(params),
          fragment: nil
      }
      |> URI.to_string()
    end
  end

  defp socket_url(_url, _host_id), do: nil

  @doc false
  def socket_version(url, format) when format in ["json_v2", "etf_v1"] do
    vsn = if format == "json_v2", do: "2.0.0", else: "3.0.0"

    if is_binary(url) do
      uri = URI.parse(url)

      {versions, params} =
        URI.query_decoder(uri.query || "") |> Enum.split_with(fn {key, _} -> key == "vsn" end)

      if Enum.all?(versions, fn {_, requested} -> requested == vsn end),
        do: {:ok, URI.to_string(%{uri | query: query(params)}), vsn},
        else: {:error, :conflicting_transport_version}
    else
      {:ok, nil, vsn}
    end
  end

  def socket_version(_url, _format), do: {:error, :invalid_wire_format}

  defp query([]), do: nil
  defp query(params), do: URI.encode_query(params)

  defp config_home do
    case System.get_env("XDG_CONFIG_HOME") do
      nil -> Path.expand("~/.config")
      "" -> Path.expand("~/.config")
      path -> path
    end
  end

  defp default_work_dir do
    Path.expand("~/.local/share/backplane/host_agent")
  end

  defp hostname do
    case :inet.gethostname() do
      {:ok, name} -> List.to_string(name)
      _ -> "host"
    end
  end
end
