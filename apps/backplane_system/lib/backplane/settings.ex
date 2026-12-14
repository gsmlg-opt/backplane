defmodule Backplane.Settings do
  @moduledoc """
  Runtime configuration layer. Settings stored in system_settings table,
  cached in ETS, broadcast via PubSub on change.

  - `get/1` reads from ETS (fast path)
  - `set/2` writes to DB, updates ETS, broadcasts change
  """

  use GenServer

  require Logger

  alias Backplane.OutboundProxies
  alias Backplane.Repo
  alias Backplane.Settings.Setting

  import Ecto.Query

  @table :backplane_settings
  @pubsub Backplane.PubSub
  @topic "settings:changed"

  # --- Defaults ---

  @defaults %{
    "auth.ttl.transaction" => %{
      value: 600,
      type: "integer",
      desc: "Login and authorization transaction lifetime in seconds"
    },
    "auth.ttl.mfa_challenge" => %{
      value: 300,
      type: "integer",
      desc: "MFA challenge lifetime in seconds"
    },
    "auth.ttl.enrollment" => %{
      value: 600,
      type: "integer",
      desc: "Pending TOTP enrollment lifetime in seconds"
    },
    "auth.ttl.recent" => %{
      value: 300,
      type: "integer",
      desc: "Recent authentication window in seconds"
    },
    "auth.ttl.verify" => %{
      value: 86400,
      type: "integer",
      desc: "Email confirmation lifetime in seconds"
    },
    "auth.ttl.reset" => %{
      value: 1200,
      type: "integer",
      desc: "Password reset lifetime in seconds"
    },
    "auth.ttl.invite" => %{
      value: 259_200,
      type: "integer",
      desc: "Invitation lifetime in seconds"
    },
    "auth.ttl.session" => %{
      value: 86400,
      type: "integer",
      desc: "Browser session absolute lifetime in seconds"
    },
    "auth.ttl.idle" => %{
      value: 43200,
      type: "integer",
      desc: "Browser session idle lifetime in seconds"
    },
    "auth.oauth.cimd_sources" => %{
      value: %{},
      type: "json",
      desc: "Approved OAuth client metadata documents and local scope/resource policy"
    },
    "auth.registration.open" => %{
      value: false,
      type: "boolean",
      desc: "Allow public account registration"
    },
    "auth.mail.from" => %{value: nil, type: "string", desc: "Verified Postmark sender address"},
    "auth.mail.postmark_credential" => %{
      value: nil,
      type: "string",
      desc: "Vault name for the Postmark server token"
    },
    "clients.auth_bypass.enabled" => %{
      value: false,
      type: "boolean",
      desc:
        "Allow anonymous MCP and LLM requests, published marketplace reads, and Skill Protocol reads when OAuth is not required"
    },
    "auth.public_read.skills" => %{
      value: false,
      type: "boolean",
      desc: "Allow anonymous Skill Protocol reads"
    },
    "auth.public_read.plugins" => %{
      value: false,
      type: "boolean",
      desc: "Allow anonymous plugin registry reads"
    },
    "auth.public_read.marketplace" => %{
      value: false,
      type: "boolean",
      desc: "Allow anonymous published marketplace reads"
    },
    # SecretHub credential publication through the local SecretHub Agent
    "secrethub.sync.enabled" => %{
      value: false,
      type: "boolean",
      desc: "Publish API key credentials to SecretHub through the local SecretHub Agent"
    },
    "secrethub.sync.socket_path" => %{
      value: nil,
      type: "string",
      desc:
        "SecretHub Agent socket path; nil uses SECRET_HUB_AGENT_SOCKET_PATH or the Agent default"
    },
    "monitor.api_usage.enabled" => %{
      value: true,
      type: "boolean",
      desc: "Enable API account credit and usage fetching"
    },
    "llm.titles.config" => %{value: nil, type: "json", desc: "Session title generation policy"},
    # LLM auto model target preferences
    "llm.auto_models.fast.targets" => %{
      value: [],
      type: "json",
      desc: "Preferred target model ids for the fast auto model"
    },
    "llm.auto_models.smart.targets" => %{
      value: [],
      type: "json",
      desc: "Preferred target model ids for the smart auto model"
    },
    "llm.auto_models.expert.targets" => %{
      value: [],
      type: "json",
      desc: "Preferred target model ids for the expert auto model"
    },
    "llm.model_aliases.custom" => %{
      value: %{},
      type: "json",
      desc: "Custom one-to-one model aliases"
    },
    "llm.model_aliases.providers" => %{
      value: [],
      type: "json",
      desc: "Providers whose models are exposed without a provider namespace"
    },
    # Skills Hub
    "skills.always_return_tags" => %{
      value: nil,
      type: "json",
      desc: "Tags that include skills in the startup directory; nil uses individual selections"
    },
    "skills.archive.max_bytes" => %{
      value: 20_000_000,
      type: "integer",
      desc: "Maximum uploaded skill archive size in bytes"
    },
    "skills.archive.max_files" => %{
      value: 500,
      type: "integer",
      desc: "Maximum uploaded skill archive file count"
    },
    "skills.blob.local_root" => %{
      value: nil,
      type: "string",
      desc: "Local filesystem root for skill archive blob storage"
    },
    "mcp.tool_name_compatibility.enabled" => %{
      value: false,
      type: "boolean",
      desc: "Use double underscores instead of double colons in client-facing MCP tool names"
    },
    "host_agent.mcp.proxied.enabled_sources" => %{
      value: [],
      type: "json",
      desc: "Backplane MCP sources proxied by host agents"
    },
    # Managed Services
    "services.image.enabled" => %{
      value: false,
      type: "boolean",
      desc: "Allow the managed MCP image service"
    },
    "image.accept_submissions" => %{
      value: true,
      type: "boolean",
      desc: "Accept new image operations"
    },
    "image.default_generate_service" => %{
      value: nil,
      type: "string",
      desc: "Default generation service ID"
    },
    "image.default_edit_service" => %{value: nil, type: "string", desc: "Default edit service ID"},
    "image.storage_dir" => %{
      value: nil,
      type: "string",
      desc: "Persistent absolute image directory"
    },
    "image.concurrency" => %{
      value: 4,
      type: "integer",
      desc: "Maximum concurrently executing image operations"
    },
    "image.owner_concurrency" => %{
      value: 2,
      type: "integer",
      desc: "Maximum concurrent image operations per owner"
    },
    "image.queue_limit" => %{value: 64, type: "integer", desc: "Maximum queued image operations"},
    "image.reference_limit" => %{
      value: 5,
      type: "integer",
      desc: "Maximum reference images per operation"
    },
    "image.upload_max_bytes" => %{
      value: 10_485_760,
      type: "integer",
      desc: "Maximum uploaded image bytes"
    },
    "image.output_max_bytes" => %{
      value: 33_554_432,
      type: "integer",
      desc: "Maximum original output bytes"
    },
    "image.preview_max_bytes" => %{
      value: 2_097_152,
      type: "integer",
      desc: "Maximum encoded preview bytes"
    },
    "image.resource_max_bytes" => %{
      value: 2_097_152,
      type: "integer",
      desc: "Maximum encoded inline MCP resource bytes"
    },
    "image.max_pixels" => %{
      value: 32_000_000,
      type: "integer",
      desc: "Maximum decoded image pixels"
    },
    "image.asset_days" => %{value: 30, type: "integer", desc: "Image asset retention days"},
    "image.operation_days" => %{
      value: 90,
      type: "integer",
      desc: "Operation and idempotency retention days"
    },
    "services.day.enabled" => %{
      value: true,
      type: "boolean",
      desc: "Enable day_ex datetime service"
    },
    "services.web.enabled" => %{
      value: true,
      type: "boolean",
      desc: "Enable web fetch service"
    },
    "services.memory.enabled" => %{
      value: true,
      type: "boolean",
      desc: "Enable the managed Memory MCP service"
    },
    # Memory capture controls
    "memory.event_gap_grace_seconds" => %{
      value: 60,
      type: "integer",
      desc: "Final session processing gap grace in seconds (allowed range 1..3600)"
    },
    "memory.host_batch_max_events" => %{
      value: 100,
      type: "integer",
      desc: "Maximum events in one host capture upload batch (allowed range 1..100)"
    },
    "memory.host_batch_max_bytes" => %{
      value: 524_288,
      type: "integer",
      desc: "Maximum uncompressed host capture batch bytes (allowed range 1..524288)"
    },
    "memory.host_spool_max_bytes" => %{
      value: 67_108_864,
      type: "integer",
      desc: "Default host capture spool capacity in bytes (allowed range 1..1073741824)"
    },
    "memory.host_spool_max_age_days" => %{
      value: 30,
      type: "integer",
      desc: "Host capture unacknowledged-event age warning in days (allowed range 1..3660)"
    },
    "memory.session_stale_after_seconds" => %{
      value: 10_800,
      type: "integer",
      desc: "Session inactivity before fallback closure in seconds (allowed range 60..10800)"
    },
    "memory.fallback_sweep_batch_size" => %{
      value: 100,
      type: "integer",
      desc: "Maximum stale-session candidates per fallback sweep (allowed range 1..500)"
    },
    "memory.distill_delay_seconds" => %{
      value: 600,
      type: "integer",
      desc:
        "Delay after session close before background distillation in seconds (allowed range 0..86400)"
    },
    "memory.distill_max_concurrency" => %{
      value: 2,
      type: "integer",
      desc: "Maximum concurrent background distillation runs (allowed range 1..8)"
    },
    "diagnostics.host_write.enabled" => %{
      value: false,
      type: "boolean",
      desc: "Allow authorized Host Agents to upload registered diagnostics sources"
    },
    "diagnostics.analysis.model" => %{
      value: nil,
      type: "string",
      desc: "Backplane model alias for automatic diagnostics analysis"
    },
    "diagnostics.analysis.policy_version" => %{
      value: 1,
      type: "integer",
      desc: "Diagnostics analysis policy version"
    },
    "diagnostics.analysis.daily_calls" => %{
      value: 50,
      type: "integer",
      desc: "Daily diagnostics model calls"
    },
    "diagnostics.analysis.daily_tokens" => %{
      value: 1_024_000,
      type: "integer",
      desc: "Daily diagnostics token allowance"
    },
    "diagnostics.analysis.daily_cost_micros" => %{
      value: 0,
      type: "integer",
      desc: "Daily cost allowance in configured currency micros"
    },
    "diagnostics.analysis.request_cost_micros" => %{
      value: 0,
      type: "integer",
      desc: "Conservative reserved cost per diagnostics model call"
    },
    "diagnostics.analysis.cooldown_seconds" => %{
      value: 1_800,
      type: "integer",
      desc: "Cooldown between analyses for an issue"
    },
    "diagnostics.retention.success_days" => %{
      value: 7,
      type: "integer",
      desc: "Successful diagnostics event retention in days"
    },
    "diagnostics.retention.exception_days" => %{
      value: 30,
      type: "integer",
      desc: "Exception evidence retention in days"
    },
    "diagnostics.retention.summary_days" => %{
      value: 180,
      type: "integer",
      desc: "Diagnostics report summary retention in days"
    },
    # Observability v2 policy (PR-04)
    "observability.llm_proxy.enabled" => %{
      value: true,
      type: "boolean",
      desc: "Enable LLM proxy observability event emission"
    },
    "observability.llm_proxy.persist" => %{
      value: true,
      type: "boolean",
      desc: "Persist LLM proxy access records via the v2 writer"
    },
    "observability.llm_proxy.retention_days" => %{
      value: 90,
      type: "integer",
      desc: "LLM proxy access record retention in days (1..3660)"
    },
    "observability.llm_proxy.payload_mode" => %{
      value: "none",
      type: "string",
      desc: "LLM payload capture mode: none, hash, sampled, or full"
    },
    "observability.llm_proxy.sample_rate" => %{
      value: 1.0,
      type: "float",
      desc: "LLM observability sampling rate (0.0..1.0)"
    },
    "observability.mcp_proxy.enabled" => %{
      value: true,
      type: "boolean",
      desc: "Enable MCP proxy observability event emission"
    },
    "observability.mcp_proxy.persist" => %{
      value: true,
      type: "boolean",
      desc: "Persist MCP proxy access records via the v2 writer"
    },
    "observability.mcp_proxy.retention_days" => %{
      value: 30,
      type: "integer",
      desc: "MCP proxy access record retention in days (1..3660)"
    },
    "observability.mcp_proxy.payload_mode" => %{
      value: "none",
      type: "string",
      desc: "MCP payload capture mode: none, hash, sampled, or full"
    },
    "observability.mcp_proxy.sample_rate" => %{
      value: 1.0,
      type: "float",
      desc: "MCP observability sampling rate (0.0..1.0)"
    },
    "observability.audit.enabled" => %{
      value: true,
      type: "boolean",
      desc: "Enable audit log retention and pruning"
    },
    "observability.audit.retention_days" => %{
      value: 180,
      type: "integer",
      desc: "Audit log retention in days (1..3660)"
    },
    "observability.writer.batch_size" => %{
      value: nil,
      type: "integer",
      desc: "Shared writer batch size override (1..5000); nil uses domain defaults"
    },
    "observability.writer.flush_interval_ms" => %{
      value: 250,
      type: "integer",
      desc: "Writer flush interval in milliseconds (50..60000)"
    },
    "observability.writer.queue_capacity" => %{
      value: nil,
      type: "integer",
      desc: "Shared writer queue capacity override (100..1000000); nil uses domain defaults"
    }
  }

  # --- Client API ---

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Returns the seeded default for a known setting key."
  @spec default_value(String.t()) :: term()
  def default_value(key) when is_binary(key), do: get_default(key)

  @doc "Get a setting value by key. Reads from ETS (fast)."
  @spec get(String.t()) :: term()
  def get(key) when is_binary(key) do
    case :ets.lookup(@table, key) do
      [{^key, value}] -> value
      [] -> get_default(key)
    end
  end

  @doc "Set a setting value. Writes to DB, updates ETS, broadcasts."
  @spec set(String.t(), term()) :: :ok | {:error, term()}
  def set(key, value) when is_binary(key) do
    GenServer.call(__MODULE__, {:set, key, value})
  end

  @doc "Publish a group of related settings after the entire database transaction commits."
  def set_many(values) when is_map(values), do: GenServer.call(__MODULE__, {:set_many, values})

  @doc "Atomically save settings and their outbound proxy selections."
  @spec set_with_proxy_bindings([{String.t(), term()}], map()) :: :ok | {:error, term()}
  def set_with_proxy_bindings(settings, bindings) when is_list(settings) and is_map(bindings) do
    GenServer.call(__MODULE__, {:set_with_proxy_bindings, settings, bindings})
  end

  @type expectation :: {String.t(), term()}

  @doc "Get several setting values from one serialized snapshot."
  @spec get_many([String.t()]) :: %{String.t() => term()}
  def get_many(keys) when is_list(keys) do
    GenServer.call(__MODULE__, {:get_many, keys})
  end

  @doc "Get several settings only after the authoritative initial load succeeds."
  @spec fetch_many([String.t()]) :: {:ok, %{String.t() => term()}} | {:error, term()}
  def fetch_many(keys) when is_list(keys) do
    GenServer.call(__MODULE__, {:fetch_many, keys})
  end

  @doc "Set a value only when all expected settings still match."
  @spec set_if(String.t(), term(), [expectation()]) ::
          :ok | {:error, {:condition_failed, String.t()}} | {:error, term()}
  def set_if(key, value, expectations)
      when is_binary(key) and is_list(expectations) do
    GenServer.call(__MODULE__, {:set_if, key, value, expectations})
  end

  @doc "Get all settings as a map."
  @spec all() :: map()
  def all do
    @table
    |> :ets.tab2list()
    |> Map.new()
  end

  @doc "List all setting definitions with metadata."
  @spec list_definitions() :: [map()]
  def list_definitions, do: []

  @doc "Subscribe to setting changes."
  def subscribe do
    Phoenix.PubSub.subscribe(@pubsub, @topic)
  end

  @doc "The PubSub topic for setting changes."
  def topic, do: @topic

  # --- Server ---

  @impl true
  def init(_opts) do
    table = :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    send(self(), :seed_and_load)
    {:ok, %{table: table, load_status: :loading}}
  end

  @impl true
  def handle_info(:seed_and_load, state) do
    seed_defaults()
    load_status = load_all()
    {:noreply, %{state | load_status: load_status}}
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def handle_call({:get_many, keys}, _from, state) do
    values = Map.new(keys, fn key -> {key, get(key)} end)
    {:reply, values, state}
  end

  def handle_call({:fetch_many, keys}, _from, %{load_status: :ok} = state) do
    values = Map.new(keys, fn key -> {key, get(key)} end)
    {:reply, {:ok, values}, state}
  end

  def handle_call({:fetch_many, keys}, _from, %{load_status: {:error, _reason}} = state) do
    case load_all() do
      :ok ->
        values = Map.new(keys, fn key -> {key, get(key)} end)
        {:reply, {:ok, values}, %{state | load_status: :ok}}

      {:error, reason} ->
        {:reply, {:error, reason}, %{state | load_status: {:error, reason}}}
    end
  end

  def handle_call({:fetch_many, _keys}, _from, %{load_status: :loading} = state) do
    {:reply, {:error, :loading}, state}
  end

  def handle_call({:set, key, value}, _from, state) do
    persist_setting(key, value, state)
  end

  def handle_call({:set_many, values}, _from, state) do
    result =
      Repo.transaction(fn ->
        Enum.each(Enum.sort(values), fn {key, value} ->
          case write_setting(key, value) do
            {:ok, _} -> :ok
            {:error, reason} -> Repo.rollback(reason)
          end
        end)
      end)

    case result do
      {:ok, _} ->
        :ets.insert(@table, Map.to_list(values))

        Enum.each(values, fn {key, value} ->
          Phoenix.PubSub.broadcast(@pubsub, @topic, {:setting_changed, key, value})
        end)

        {:reply, :ok, state}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:set_with_proxy_bindings, settings, bindings}, _from, state) do
    result =
      Repo.transact(fn ->
        with :ok <- OutboundProxies.set_bindings(bindings) do
          write_settings(settings)
        end
      end)

    case result do
      {:ok, :saved} ->
        publish_settings(settings)
        {:reply, :ok, state}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:set_if, key, value, expectations}, _from, state) do
    case get(key) do
      current when current === value ->
        {:reply, :ok, state}

      _current ->
        case Enum.find(expectations, fn {expected_key, expected_value} ->
               get(expected_key) !== expected_value
             end) do
          nil ->
            persist_setting(key, value, state)

          {failed_key, _expected_value} ->
            {:reply, {:error, {:condition_failed, failed_key}}, state}
        end
    end
  end

  # --- Private ---

  defp persist_setting(key, value, state) do
    persist_single_setting(key, value, state)
  end

  defp persist_single_setting(key, value, state) do
    case write_setting(key, value) do
      {:ok, _} ->
        publish_settings([{key, value}])
        {:reply, :ok, state}

      {:error, changeset} ->
        {:reply, {:error, changeset}, state}
    end
  end

  defp publish_settings(settings) do
    :ets.insert(@table, settings)

    Enum.each(settings, fn {key, value} ->
      Phoenix.PubSub.broadcast(@pubsub, @topic, {:setting_changed, key, value})
    end)
  end

  defp write_settings(settings) do
    Enum.reduce_while(settings, {:ok, :saved}, fn {key, value}, acc ->
      case write_setting(key, value) do
        {:ok, _setting} -> {:cont, acc}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp write_setting(key, value) do
    wrapped = %{"v" => value}
    now = DateTime.utc_now()
    type = get_in(@defaults, [key, :type]) || "string"
    desc = get_in(@defaults, [key, :desc])

    case Repo.get(Setting, key) do
      nil ->
        %Setting{}
        |> Setting.changeset(%{key: key, value: wrapped, value_type: type, description: desc})
        |> Map.put(:action, :insert)
        |> Repo.insert()

      existing ->
        existing
        |> Ecto.Changeset.change(value: wrapped, updated_at: now)
        |> Repo.update()
    end
  end

  defp seed_defaults do
    for {key, meta} <- @defaults do
      unless Repo.get(Setting, key) do
        %Setting{}
        |> Setting.changeset(%{
          key: key,
          value: %{"v" => meta.value},
          value_type: meta.type,
          description: meta.desc
        })
        |> Map.put(:action, :insert)
        |> Repo.insert()
      end
    end

    Logger.debug("Settings: seeded #{map_size(@defaults)} defaults")
  rescue
    e ->
      Logger.warning("Settings: seed failed: #{Exception.message(e)}")
  end

  @doc false
  @spec load_all(module()) :: :ok | {:error, Exception.t()}
  def load_all(repo \\ Repo) do
    settings = repo.all(from(s in Setting, select: {s.key, s.value}))

    for {key, wrapped} <- settings do
      value = unwrap(wrapped)
      :ets.insert(@table, {key, value})
    end

    Logger.debug("Settings: loaded #{length(settings)} settings into ETS")
    :ok
  rescue
    e ->
      Logger.warning("Settings: load failed: #{Exception.message(e)}")
      {:error, e}
  end

  defp unwrap(%{"v" => value}), do: value
  defp unwrap(other), do: other

  defp get_default(key) do
    case Map.get(@defaults, key) do
      %{value: value} -> value
      nil -> nil
    end
  end
end
