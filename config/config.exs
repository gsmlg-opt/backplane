import Config

config :phoenix,
       :filter_parameters,
       ~w(password secret token code nonce state transaction continuation otp recovery verifier assertion user attempt verification invitation host_config_file prompt)

config :elixir, :time_zone_database, Tzdata.TimeZoneDatabase
config :tzdata, :autoupdate, :disabled

# Use the upstream artifact source without GitHub's oversized redirect headers.
config :mdex_native, artifact_source: :cloudflare, syntax_highlighter: :syntect

config :backplane_system, ecto_repos: [Backplane.Repo]

config :backplane, bootstrap_admin_emails: []

config :backplane_oauth, Backplane.Oauth,
  require_s256_pkce: true,
  cache_credentials: false,
  max_ttl: [authorization_code: 60, access_token: 600, refresh_token: 2_592_000, id_token: 3_600],
  repo: Backplane.Repo,
  issuer: "http://localhost:4220",
  token_generator: Backplane.Auth.AccessTokenGenerator,
  contexts: [
    resource_owners: Backplane.Auth.ResourceOwners
  ]

config :backplane_system, Backplane.Repo,
  database: "backplane_#{config_env()}",
  hostname: "localhost",
  show_sensitive_data_on_connection_error: true

config :backplane, Styx,
  repo: Backplane.Repo,
  queues: [
    default: 10,
    indexing: 5,
    sync: 3,
    embeddings: 2,
    llm: 5,
    memory: 3
  ],
  plugins: [
    {Styx.Cron,
     crontab: [
       {"*/5 * * * *", Backplane.Auth.Notifications},
       # Fallback sweep: every 30 minutes, leaving room for gap grace within the four-hour SLA
       {"*/30 * * * *", Backplane.Memory.Workers.FallbackSweepWorker},
       # Memory distillation: claim due session distillations every minute
       {"* * * * *", Backplane.Memory.Workers.DistillSchedulerWorker},
       # Memory embeddings: fill missing record embeddings every 5 minutes
       {"*/5 * * * *", Backplane.Memory.Workers.EmbedRecordsWorker},
       # OAuth credential refresh: every 10 minutes
       {"*/10 * * * *", Backplane.Settings.OAuthTokenRefreshWorker},
       # SecretHub publication reconciliation (no-op while disabled): every 5 minutes
       {"*/5 * * * *", Backplane.SecretHub.SyncWorker},
       # Observability retention workers
       {"0 4 * * *", Backplane.Jobs.LlmProxyRetention},
       {"15 4 * * *", Backplane.Jobs.McpProxyRetention},
       {"30 4 * * *", Backplane.Jobs.McpToolRetention},
       {"45 4 * * *", Backplane.Jobs.UsageRetention},
       {"0 5 * * *", Backplane.Audit.Pruner}
     ]}
  ]

config :backplane_memory, repo: Backplane.Repo

config :backplane_monitor, repo: Backplane.Repo

config :backplane_api, Backplane.Api.Endpoint,
  url: [host: "localhost"],
  adapter: Gaoxy.PhoenixAdapter,
  http: [
    protocols: [:http2, :http1],
    h2c: :prior_knowledge,
    # Accommodates a 128 MiB Responses WebSocket message under Gaoxy's 2x retained-byte
    # callback accounting without relaxing HTTP body limits below.
    limits: %{max_bytes: 536_870_912},
    http_limits: %{
      request_timeout: 600_000,
      read_timeout: 120_000,
      max_body_bytes: 50_000_000,
      max_buffer_bytes: 65_536
    }
  ],
  check_origin: false,
  render_errors: [
    formats: [html: Backplane.Api.ErrorHTML, json: Backplane.Api.ErrorJSON],
    layout: false
  ],
  pubsub_server: Backplane.PubSub,
  live_view: [signing_salt: "bkpln_api_lv_salt"]

config :backplane_admin, Backplane.Admin.Endpoint,
  url: [host: "localhost"],
  adapter: Gaoxy.PhoenixAdapter,
  http: [protocols: [:http2, :http1], h2c: :prior_knowledge],
  check_origin: false,
  render_errors: [
    formats: [html: Backplane.Admin.ErrorHTML, json: Backplane.Admin.ErrorJSON],
    layout: false
  ],
  pubsub_server: Backplane.PubSub,
  live_view: [signing_salt: "bkpln_admin_lv_salt"]

backplane_root = Path.expand("..", __DIR__)

# TODO(upstream): duskmoon-dev/duskmoon-bundler#3
# WORKAROUND(upstream): duskmoon-dev/duskmoon-bundler#3
# Bundler 10.0.9 fixes source scanning and gives each watcher its own scanner.
# Remove this union after verifying startup and incremental CSS rebuilds for both profiles.
web_asset_watch_dirs =
  Enum.map(
    [
      "apps/backplane_api/lib",
      "apps/backplane_api/assets",
      "apps/backplane_admin/lib",
      "apps/backplane_admin/assets",
      "deps/duskmoon_phoenix/lib",
      "deps/duskmoon_phoenix/assets/js"
    ],
    &Path.join(backplane_root, &1)
  )

config :duskmoon_bundler, :backplane_api,
  entry: Path.join(backplane_root, "apps/backplane_api/assets/js/app.js"),
  root: Path.join(backplane_root, "apps/backplane_api/assets"),
  outdir: Path.join(backplane_root, "apps/backplane_api/priv/static/assets"),
  resolve_dirs: Enum.map(["apps", "deps"], &Path.join(backplane_root, &1)),
  external: ~w(/fonts/* /images/*),
  sourcemap: :hidden,
  tailwind: [
    css: Path.join(backplane_root, "apps/backplane_api/assets/css/app.css"),
    sources: [
      %{base: Path.join(backplane_root, "apps/backplane_api/lib"), pattern: "**/*.{ex,heex}"},
      %{
        base: Path.join(backplane_root, "apps/backplane_api/assets"),
        pattern: "**/*.{css,js,ts,jsx,tsx}"
      },
      %{base: Path.join(backplane_root, "deps/duskmoon_phoenix/lib"), pattern: "**/*.{ex,heex}"},
      %{
        base: Path.join(backplane_root, "deps/duskmoon_phoenix/assets/js"),
        pattern: "**/*.{js,ts,jsx,tsx}"
      }
    ]
  ],
  server: [
    prefix: "/assets",
    watch_dirs: web_asset_watch_dirs
  ]

config :duskmoon_bundler, :backplane_admin,
  entry: Path.join(backplane_root, "apps/backplane_admin/assets/js/app.js"),
  root: Path.join(backplane_root, "apps/backplane_admin/assets"),
  outdir: Path.join(backplane_root, "apps/backplane_admin/priv/static/assets"),
  resolve_dirs: Enum.map(["apps", "deps"], &Path.join(backplane_root, &1)),
  external: ~w(/fonts/* /images/*),
  sourcemap: :hidden,
  tailwind: [
    css: Path.join(backplane_root, "apps/backplane_admin/assets/css/app.css"),
    sources: [
      %{base: Path.join(backplane_root, "apps/backplane_admin/lib"), pattern: "**/*.{ex,heex}"},
      %{
        base: Path.join(backplane_root, "apps/backplane_admin/assets"),
        pattern: "**/*.{css,js,ts,jsx,tsx}"
      },
      %{base: Path.join(backplane_root, "deps/duskmoon_phoenix/lib"), pattern: "**/*.{ex,heex}"},
      %{
        base: Path.join(backplane_root, "deps/duskmoon_phoenix/assets/js"),
        pattern: "**/*.{js,ts,jsx,tsx}"
      }
    ]
  ],
  server: [
    prefix: "/assets",
    watch_dirs: web_asset_watch_dirs
  ]

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [
    :request_id,
    :trace_id,
    :span_id,
    :client_id,
    :method,
    :path,
    :status,
    :duration_us,
    :remote_ip,
    :rpc_method,
    :upstream,
    :reason,
    :exit_status,
    :project_id,
    :error,
    :event,
    :provider,
    :result,
    :consecutive_failures,
    :tool,
    :duration_ms
  ]

# Use Formata for strict JSON parsing in Phoenix and LiveView.
config :phoenix, :json_library, Formata.JSON

config :gettext, :default_locale, "en"
config :backplane_admin, Backplane.Admin.Gettext, default_locale: "en"

# Relayixir is used as a library; Phoenix endpoints handle HTTP serving
config :relayixir, start_server: false

config :backplane, Backplane.Settings.OAuthRefresher,
  anthropic_token_url: "https://platform.claude.com/v1/oauth/token",
  openai_token_url: "https://auth.openai.com/oauth/token",
  google_token_url: "https://oauth2.googleapis.com/token",
  xai_token_url: "https://auth.x.ai/oauth2/token"

config :backplane_host_agent, start_on_application: true

config :backplane_telemetry, BackplaneTelemetry.TelemetryLogger,
  log_to_logger: true,
  log_to_console: false,
  log_to_file: nil

# Runtime sink inherits legacy logger keys via RuntimeConfig for one release.
config :backplane_telemetry, Backplane.Observability.RuntimeSink,
  log_to_logger: true,
  log_to_console: false,
  log_to_file: nil

# Boot-time Observability v2 overrides (tests and emergency rollback).
# Operational policy defaults come from system_settings observability.* keys.
config :backplane_telemetry,
  observability_v2_enabled: false,
  observability_v2_llm_write: false,
  observability_v2_mcp_write: false,
  observability_v2_runtime_sink: false,
  use_legacy_telemetry_logger: false

import_config "#{config_env()}.exs"
