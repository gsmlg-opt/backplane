import Config

config :backplane_auth, resource_auth_mode: :development

config :backplane, env: :dev
config :backplane_auth, allow_insecure_resource_origins: true

config :backplane_system, Backplane.Repo,
  username: System.get_env("PGUSER", System.get_env("USER", "postgres")),
  password: System.get_env("PGPASSWORD", "postgres"),
  socket_dir: System.get_env("PGHOST", "/tmp"),
  # Scheduled host syncs can otherwise fill devenv's runtime filesystem with SQL logs.
  log: if(System.get_env("BACKPLANE_SQL_LOG") in ["1", "true"], do: :debug, else: false),
  stacktrace: true,
  show_sensitive_data_on_connection_error: true,
  pool_size: 10,
  types: Backplane.PostgrexTypes

config :backplane_api, dev_routes: true
config :backplane_admin, dev_routes: true

secret_key_base =
  "dev_secret_key_base_that_is_at_least_64_bytes_long_for_development_only_do_not_use"

config :backplane,
  secret_key_base: secret_key_base,
  api_url: "http://localhost:4220",
  admin_url: "http://localhost:4221"

web_reloadable_apps = [
  :backplane,
  :backplane_admin,
  :backplane_api,
  :backplane_ai_protocol,
  :backplane_auth,
  :backplane_llama,
  :backplane_mcp,
  :backplane_mcp_protocol,
  :backplane_memory,
  :backplane_monitor,
  :backplane_plugins,
  :backplane_skills,
  :backplane_system,
  :backplane_telemetry,
  :day_ex,
  :math_ex,
  :relayixir
]

config :backplane_api, Backplane.Api.Endpoint,
  http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}, port: 4220],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  reloadable_apps: web_reloadable_apps,
  secret_key_base: secret_key_base,
  watchers: [
    duskmoon_bundler_api: {Mix.Tasks.DuskmoonBundler.Dev, :run, [["backplane_api", "--tailwind"]]}
  ]

config :backplane_memory, llm_proxy_url: "http://localhost:4220"

config :backplane_admin, Backplane.Admin.Endpoint,
  http: [ip: {0, 0, 0, 0}, port: 4221],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  reloadable_apps: web_reloadable_apps,
  secret_key_base: secret_key_base,
  watchers: [
    duskmoon_bundler_admin:
      {Mix.Tasks.DuskmoonBundler.Dev, :run, [["backplane_admin", "--tailwind"]]}
  ]

config :backplane_api, Backplane.Api.Endpoint,
  live_reload: [
    patterns: [
      ~r"apps/backplane_api/priv/static/(?!uploads/).*(js|css|png|jpeg|jpg|gif|svg)$",
      ~r"apps/backplane_api/lib/backplane/api/(controllers|channels|components)/.*(ex|heex)$"
    ]
  ]

config :backplane_admin, Backplane.Admin.Endpoint,
  live_reload: [
    patterns: [
      ~r"apps/backplane_admin/priv/static/(?!uploads/).*(js|css|png|jpeg|jpg|gif|svg)$",
      ~r"apps/backplane_admin/lib/backplane/admin/(controllers|live|components)/.*(ex|heex)$"
    ]
  ]

config :logger, level: :debug

config :phoenix, :stacktrace_depth, 20
config :phoenix, :plug_init_mode, :runtime

config :backplane_host_agent,
  config_path: Path.expand("../_build/backplane/host_agent.yaml", __DIR__),
  start_on_application: false,
  telemetry_logger: true

config :backplane_telemetry, BackplaneTelemetry.TelemetryLogger,
  log_to_logger: true,
  log_to_console: true,
  log_to_file: "/tmp/backplane-telemetry.jsonl"

config :backplane_telemetry, Backplane.Observability.RuntimeSink,
  log_to_logger: true,
  log_to_console: true,
  log_to_file: "/tmp/backplane-telemetry.jsonl"

# Enable MCP protocol session persistence in development
if System.get_env("ENABLE_SESSION_STORE") == "true" do
  config :backplane_mcp_protocol, :session_store,
    enabled: true,
    adapter: Backplane.McpProtocol.Server.Session.Store.Redis,
    redis_url: System.get_env("REDIS_URL", "redis://localhost:6379/0"),
    pool_size: String.to_integer(System.get_env("REDIS_POOL_SIZE", "10")),
    ttl: String.to_integer(System.get_env("SESSION_TTL", "1800000")),
    namespace: System.get_env("SESSION_NAMESPACE", "backplane_mcp_protocol:sessions"),
    connection_name: :backplane_mcp_protocol_redis
end
