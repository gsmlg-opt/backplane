import Config

if diagnostics_proxy = System.get_env("BACKPLANE_DIAGNOSTICS_PROXY_URL") do
  config :backplane_diagnostics,
    llm_proxy_url: diagnostics_proxy,
    proxy_token_env: System.get_env("BACKPLANE_DIAGNOSTICS_PROXY_TOKEN_ENV")
end

parse_csv_env = fn name ->
  name
  |> System.get_env("")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))
end

if config_env() == :prod do
  Backplane.Config.Validator.validate_runtime_client_credentials!()

  responses_ws_infinity_keys = [
    :max_lifetime_ms,
    :downstream_read_timeout_ms,
    :downstream_ping_interval_ms,
    :upstream_ping_interval_ms,
    :upstream_idle_timeout_ms
  ]

  responses_ws_keys = ~w(
    max_message_bytes max_bytes max_string_bytes max_depth max_map_entries
    max_list_length max_nodes max_response_ids
    max_lifetime_ms first_create_timeout_ms attach_timeout_ms
    connect_timeout_ms opening_timeout_ms write_timeout_ms
    submission_timeout_ms delivery_ack_timeout_ms callback_timeout_ms
    close_timeout_ms cleanup_timeout_ms downstream_read_timeout_ms
    downstream_ping_interval_ms downstream_pong_timeout_ms
    upstream_ping_interval_ms upstream_pong_timeout_ms
    upstream_idle_timeout_ms max_pending_submits
  )a

  responses_ws_limits =
    for key <- responses_ws_keys,
        name = "BACKPLANE_RESPONSES_WS_" <> String.upcase(Atom.to_string(key)),
        value = System.get_env(name),
        value != nil,
        into: %{} do
      trimmed = String.trim(value)

      if key in responses_ws_infinity_keys and String.downcase(trimmed) == "infinity" do
        {key, :infinity}
      else
        case Integer.parse(trimmed) do
          {limit, ""} when limit > 0 ->
            {key, limit}

          _ ->
            if key in responses_ws_infinity_keys do
              raise ArgumentError, "#{name} must be a positive integer or \"infinity\""
            else
              raise ArgumentError, "#{name} must be a positive integer"
            end
        end
      end
    end

  config :backplane_llama, Backplane.LLM.ResponsesWebSocket.Limits, responses_ws_limits

  config :backplane_system, Backplane.Repo, types: Backplane.PostgrexTypes

  config_path = System.get_env("BACKPLANE_CONFIG", "backplane.toml")

  if File.exists?(config_path) do
    backplane_config = Backplane.Config.load!(config_path)

    # Database
    if db_url = get_in(backplane_config, [:database, :url]) do
      config :backplane_system, Backplane.Repo, url: db_url
    end

    # Backplane server settings
    bp = backplane_config[:backplane]

    if bp do
      config :backplane,
        host: bp.host,
        port: bp.port,
        config_path: config_path
    end

    # Upstream MCP servers to proxy
    config :backplane, upstreams: backplane_config[:upstream] || []

    # Pre-seeded clients (upserted on boot)
    config :backplane, client_seeds: backplane_config[:clients] || []

    # Audit settings
    if audit = backplane_config[:audit] do
      config :backplane,
        audit_enabled: audit.enabled,
        audit_retention_days: audit.retention_days
    end

    # Cache settings
    if cache = backplane_config[:cache] do
      config :backplane,
        cache_enabled: cache.enabled,
        cache_max_entries: cache.max_entries
    end

    # Telemetry settings (deprecated: prefer RuntimeSink; legacy key honored one release)
    if telemetry = backplane_config[:telemetry] do
      config :backplane_telemetry, BackplaneTelemetry.TelemetryLogger,
        log_to_logger: telemetry.log_to_logger,
        log_to_console: telemetry.log_to_console,
        log_to_file: telemetry.log_to_file

      config :backplane_telemetry, Backplane.Observability.RuntimeSink,
        log_to_logger: telemetry.log_to_logger,
        log_to_console: telemetry.log_to_console,
        log_to_file: telemetry.log_to_file
    end
  end

  # Phoenix Endpoint — production configuration
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST", "localhost")
  server? = System.get_env("PHX_SERVER") in ["1", "true", "TRUE", "yes", "YES"]

  api_port =
    case System.get_env("BACKPLANE_API_PORT") || System.get_env("BACKPLANE_PORT") ||
           System.get_env("PORT") do
      nil -> 4100
      port_str -> String.to_integer(port_str)
    end

  admin_port =
    case System.get_env("BACKPLANE_ADMIN_PORT") do
      nil -> 4101
      port_str -> String.to_integer(port_str)
    end

  api_read_timeout =
    case Integer.parse(System.get_env("BACKPLANE_API_READ_TIMEOUT_MS", "120000")) do
      {timeout, ""} when timeout > 0 -> timeout
      _ -> raise "BACKPLANE_API_READ_TIMEOUT_MS must be a positive integer in milliseconds"
    end

  api_http_limits =
    Application.fetch_env!(:backplane_api, Backplane.Api.Endpoint)
    |> Keyword.fetch!(:http)
    |> Keyword.fetch!(:http_limits)
    |> Map.put(:read_timeout, api_read_timeout)

  config :backplane_memory, llm_proxy_url: "http://127.0.0.1:#{api_port}"

  api_url =
    System.get_env("BACKPLANE_API_URL", "http://#{host}:#{api_port}") |> String.trim_trailing("/")

  admin_url = System.get_env("BACKPLANE_ADMIN_URL", "http://#{host}:#{admin_port}")
  bootstrap_admin_emails = parse_csv_env.("BACKPLANE_BOOTSTRAP_ADMIN_EMAILS")

  config :backplane,
    secret_key_base: secret_key_base,
    api_url: api_url,
    admin_url: admin_url,
    bootstrap_admin_emails: bootstrap_admin_emails

  config :backplane_oauth, Backplane.Oauth, issuer: api_url

  config :backplane_api, Backplane.Api.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [ip: {0, 0, 0, 0}, port: api_port, http_limits: api_http_limits],
    secret_key_base: secret_key_base,
    server: server?

  config :backplane_admin, Backplane.Admin.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [ip: {0, 0, 0, 0}, port: admin_port],
    secret_key_base: secret_key_base,
    server: server?
end
