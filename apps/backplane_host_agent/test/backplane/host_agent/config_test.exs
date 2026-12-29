defmodule Backplane.HostAgent.ConfigTest do
  use ExUnit.Case, async: false

  alias Backplane.HostAgent.Config

  setup do
    environment = System.get_env() |> Map.take(["BACKPLANE_HOST_AGENT_CONFIG", "XDG_CONFIG_HOME"])
    config_path = Application.fetch_env(:backplane_host_agent, :config_path)
    System.delete_env("BACKPLANE_HOST_AGENT_CONFIG")
    Application.delete_env(:backplane_host_agent, :config_path)

    on_exit(fn ->
      System.delete_env("BACKPLANE_HOST_AGENT_CONFIG")
      System.delete_env("XDG_CONFIG_HOME")
      System.put_env(environment)

      case config_path do
        {:ok, path} -> Application.put_env(:backplane_host_agent, :config_path, path)
        :error -> Application.delete_env(:backplane_host_agent, :config_path)
      end
    end)
  end

  test "missing wire format uses JSON, generated configs select ETF and explicit vsn must agree" do
    raw = %{
      "agent" => %{"hub_url" => "https://hub.example/base/?extra=x&vsn=2.0.0", "host_id" => "a&b"}
    }

    assert {:ok, %{wire_format: "json_v2", socket_url: url}} =
             Config.from_document(raw, "agent.yaml")

    assert url == "wss://hub.example/base/host-agent/socket/websocket?extra=x&host_id=a%26b"

    assert {:error, :conflicting_transport_version} =
             Config.from_document(put_in(raw, ["agent", "wire_format"], "etf_v1"), "agent.yaml")

    assert {:error, :invalid_wire_format} =
             Config.from_document(put_in(raw, ["agent", "wire_format"], "ETF"), "agent.toml")

    for format <- ~w(json_v2 etf_v1) do
      assert Config.sample_yaml(wire_format: format) =~ "wire_format: #{format}"
      assert Config.sample_toml(wire_format: format) =~ format
    end

    assert {:ok, %{"agent" => %{"wire_format" => "etf_v1"}}} =
             Formata.decode(Config.sample_yaml(), :yaml)
  end

  test "inspection excludes the bearer token even in exception arguments" do
    token = "config-inspection-fixture-token"
    config = %Config{host_id: "inspect-host", token: token}
    refute inspect(config) =~ token
    refute Exception.format(:error, %KeyError{key: :missing, term: config}, []) =~ token
    assert config.token == token
  end

  @tag :tmp_dir
  test "rejects duplicate configuration keys and multiple YAML documents", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "invalid.yaml")

    for {bytes, code} <- [
          {"agent:\n  host_id: first\n  host_id: second\n", :duplicate_key},
          {"agent: {}\n---\nagent: {}\n", :multiple_documents}
        ] do
      File.write!(path, bytes)
      assert {:error, [%Formata.Error{code: ^code}]} = Config.load(path)
    end
  end

  @tag :tmp_dir
  test "returns file read failures and rejects non-mapping YAML roots", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "agent.yaml")
    assert {:error, :enoent} = Config.load(path)

    for bytes <- ["[]\n", "null\n", "configuration\n"] do
      File.write!(path, bytes)
      assert {:error, :invalid_yaml} = Config.load(path)
    end
  end

  @tag :tmp_dir
  test "loads agent config and computes websocket URL", %{tmp_dir: tmp_dir} do
    config_path = Path.join(tmp_dir, "agent.yaml")
    manifest_path = Path.join(tmp_dir, "manifest.json")
    work_dir = Path.join(tmp_dir, "work")

    File.write!(config_path, """
    agent:
      machine_name: t430
      hub_url: http://localhost:4220
      host_id: host-123
      token: secret-token
      interval_ms: 15000
      manifest_path: #{manifest_path}
      work_dir: #{work_dir}

    targets:
      - name: agents
        runtime: agent-skills
        path: #{Path.join(tmp_dir, "skills")}
    """)

    assert {:ok, config} = Config.load(config_path)
    assert config.machine_name == "t430"
    assert config.host_id == "host-123"
    assert config.socket_url == "ws://localhost:4220/host-agent/socket/websocket?host_id=host-123"
    assert config.interval_ms == 15_000

    assert [
             %{
               name: "agents",
               runtime: "agent-skills",
               path: _target_path,
               enabled: true
             }
           ] = config.targets
  end

  @tag :tmp_dir
  test "parses http_bind and http_port for the local memory API", %{tmp_dir: tmp_dir} do
    config_path = Path.join(tmp_dir, "agent.yaml")

    File.write!(config_path, """
    agent:
      machine_name: t430
      hub_url: http://localhost:4220
      host_id: host-123
      token: secret-token
      manifest_path: #{Path.join(tmp_dir, "manifest.json")}
      work_dir: #{Path.join(tmp_dir, "work")}
      http_bind: 0.0.0.0
      http_port: 4321
    """)

    assert {:ok, config} = Config.load(config_path)
    assert config.http_bind == "0.0.0.0"
    assert config.http_port == 4321
  end

  @tag :tmp_dir
  test "http_port defaults to the local memory API port and http_bind to localhost", %{
    tmp_dir: tmp_dir
  } do
    config_path = Path.join(tmp_dir, "agent.yaml")

    File.write!(config_path, """
    agent:
      machine_name: t430
      hub_url: http://localhost:4220
      host_id: host-123
      token: secret-token
      manifest_path: #{Path.join(tmp_dir, "manifest.json")}
      work_dir: #{Path.join(tmp_dir, "work")}
    """)

    assert {:ok, config} = Config.load(config_path)
    assert config.http_bind == "127.0.0.1"
    assert config.http_port == 4222
    assert [%{name: "agents", path: path, enabled: true}] = config.targets
    assert path == Path.expand("~/.agents/skills")
  end

  test "sample config includes the local memory API listen port" do
    sample = Config.sample_yaml(machine_name: "t430")

    assert sample =~ "http_bind: 127.0.0.1"
    assert sample =~ "host_id: REPLACE_WITH_AGENT_ID"
    assert sample =~ "\n  http_port: 4222\n"
    assert sample =~ "\nmemory:\n"
    assert sample =~ "\ncapture:\n"
    assert sample =~ "capture_spool.db"
    assert sample =~ "upload_interval_ms: 5000"
    assert sample =~ "batch_size: 100"
    assert sample =~ "batch_bytes: 524288"
    assert sample =~ "db_path:"
    refute sample =~ "local_ttl_days:"
    refute sample =~ "max_attempts:"
    refute sample =~ "import_profiles:"
    refute sample =~ "host_sync:"
    refute sample =~ "bound_scope:"
    refute sample =~ "tombstone_relearn:"
    assert sample =~ "\ntelemetry:\n"
    assert sample =~ "sync_interval_ms: 10000"
    assert sample =~ "retention_days: 14"
    refute sample =~ "# http_port"
  end

  test "generated configs keep capture enabled and require an opt-in for host snapshots" do
    for {format, sample} <- [
          {:yaml, Config.sample_yaml()},
          {:toml, Config.sample_toml()}
        ] do
      assert {:ok, document} = Formata.decode(sample, format)
      assert document["capture"]["enabled"] == true
      assert document["capture"]["collectors"]["enabled"] == false

      assert {:ok, config} = Config.from_document(document, "agent.#{format}")
      assert config.capture.enabled
      refute config.capture.collectors.enabled
    end
  end

  test "collector opt-in is independent of capture and invalid values stay disabled" do
    for capture_enabled <- [false, true],
        collectors <- [nil, %{}, %{"enabled" => false}, %{"enabled" => "invalid"}] do
      document = %{
        "agent" => %{"host_id" => "collector-default"},
        "capture" => %{"enabled" => capture_enabled, "collectors" => collectors}
      }

      assert {:ok, config} = Config.from_document(document, "agent.yaml")
      assert config.capture.enabled == capture_enabled
      refute config.capture.collectors.enabled
    end

    for capture_enabled <- [false, true], enabled <- [true, "true"] do
      document = %{
        "agent" => %{"host_id" => "collector-opt-in"},
        "capture" => %{
          "enabled" => capture_enabled,
          "collectors" => %{"enabled" => enabled}
        }
      }

      assert {:ok, config} = Config.from_document(document, "agent.yaml")
      assert config.capture.enabled == capture_enabled
      assert config.capture.collectors.enabled
    end
  end

  @tag :tmp_dir
  test "defaults memory config from work_dir when HTTP memory API is enabled", %{tmp_dir: tmp_dir} do
    work_dir = Path.join(tmp_dir, "work")
    config_path = Path.join(tmp_dir, "agent.yaml")

    File.write!(config_path, """
    agent:
      machine_name: t430
      hub_url: http://localhost:4220
      host_id: host-123
      token: secret-token
      manifest_path: #{Path.join(tmp_dir, "manifest.json")}
      work_dir: #{work_dir}
    """)

    assert {:ok, config} = Config.load(config_path)

    assert config.capture_spool_overrides == []

    assert config.memory == %{
             enabled: true,
             db_path: Path.join(work_dir, "memory/host_agent_memory.db"),
             sync_interval_ms: 5_000,
             sync_batch_size: 50
           }

    assert Map.delete(config.capture, :collectors) == %{
             enabled: true,
             db_path: Path.join(work_dir, "memory/capture_spool.db"),
             encryption_key_env: nil,
             upload_interval_ms: 5_000,
             batch_size: 100,
             batch_bytes: 524_288,
             spool_max_bytes: 64 * 1024 * 1024,
             spool_max_age_days: 30,
             retry_base_ms: 1_000,
             retry_max_ms: 300_000,
             compaction_batch_size: 100
           }

    refute config.capture.collectors.enabled

    assert config.telemetry == %{
             enabled: true,
             dir: Path.join(work_dir, "telemetry"),
             sync_interval_ms: 10_000,
             sync_batch_size: 100,
             retention_days: 14
           }
  end

  @tag :tmp_dir
  test "parses collectors defaults and overrides", %{tmp_dir: tmp_dir} do
    config_path = Path.join(tmp_dir, "agent.yaml")
    work_dir = Path.join(tmp_dir, "work")
    home = System.user_home!()

    File.write!(config_path, """
    agent:
      host_id: host-123
      work_dir: #{work_dir}
      http_port: 0

    capture:
      enabled: true
    """)

    assert {:ok, %{capture: %{collectors: defaults}}} = Config.load(config_path)

    assert defaults == %{
             enabled: false,
             interval_ms: 900_000,
             initial_delay_ms: 60_000,
             state_path: Path.join(work_dir, "memory/collector_state.json"),
             git: %{enabled: true, roots: [home], max_depth: 4, max_repos: 500},
             docker: %{enabled: true},
             services: %{enabled: true},
             host: %{enabled: true}
           }

    File.write!(config_path, """
    agent:
      host_id: host-123
      work_dir: #{work_dir}
      http_port: 0

    capture:
      enabled: true
      db_path: #{tmp_dir}/spool/capture.db
      collectors:
        enabled: true
        interval_ms: 1000
        initial_delay_ms: 5
        git:
          roots: ["~/code", "#{tmp_dir}/other"]
          max_depth: 2
          max_repos: 10
        docker:
          enabled: false
        host:
          enabled: false
    """)

    assert {:ok, %{capture: %{collectors: custom}}} = Config.load(config_path)

    assert custom == %{
             enabled: true,
             interval_ms: 1000,
             initial_delay_ms: 5,
             state_path: Path.join(tmp_dir, "spool/collector_state.json"),
             git: %{
               enabled: true,
               roots: [Path.join(home, "code"), Path.join(tmp_dir, "other")],
               max_depth: 2,
               max_repos: 10
             },
             docker: %{enabled: false},
             services: %{enabled: true},
             host: %{enabled: false}
           }

    File.write!(config_path, """
    agent:
      host_id: host-123
      work_dir: #{work_dir}
      http_port: 0

    capture:
      enabled: true
      collectors:
        enabled: false
    """)

    assert {:ok, %{capture: %{collectors: %{enabled: false}}}} = Config.load(config_path)

    File.write!(config_path, """
    agent:
      host_id: host-123
      work_dir: #{work_dir}
      http_port: 0

    capture:
      enabled: true
      collectors:
        git:
          roots: "~/src"
    """)

    assert {:ok, %{capture: %{collectors: %{git: %{roots: roots}}}}} = Config.load(config_path)
    assert roots == [Path.join(home, "src")]
  end

  @tag :tmp_dir
  test "parses explicit capture config and safe fallbacks", %{tmp_dir: tmp_dir} do
    config_path = Path.join(tmp_dir, "agent.yaml")
    work_dir = Path.join(tmp_dir, "work")
    capture_path = Path.join(tmp_dir, "capture.db")

    File.write!(config_path, """
    agent:
      host_id: host-123
      work_dir: #{work_dir}
      http_port: 0

    capture:
      enabled: true
      db_path: #{capture_path}
      encryption_key_env: BACKPLANE_CAPTURE_SPOOL_KEY
      upload_interval_ms: 250
      batch_size: 8
      batch_bytes: 4096
      spool_max_bytes: 1048576
      spool_max_age_days: 7
      retry_base_ms: 250
      retry_max_ms: 4000
      compaction_batch_size: 25
    """)

    assert {:ok, config} = Config.load(config_path)

    assert config.capture_spool_overrides == [:spool_max_bytes, :spool_max_age_days]

    assert Map.delete(config.capture, :collectors) == %{
             enabled: true,
             db_path: capture_path,
             encryption_key_env: "BACKPLANE_CAPTURE_SPOOL_KEY",
             upload_interval_ms: 250,
             batch_size: 8,
             batch_bytes: 4096,
             spool_max_bytes: 1_048_576,
             spool_max_age_days: 7,
             retry_base_ms: 250,
             retry_max_ms: 4_000,
             compaction_batch_size: 25
           }

    File.write!(config_path, """
    agent:
      host_id: host-123
      work_dir: #{work_dir}
      http_port: 0

    capture:
      enabled: invalid
      db_path: ""
      upload_interval_ms: 0
      batch_size: -1
      batch_bytes: nope
      spool_max_bytes: 0
      spool_max_age_days: old
      retry_base_ms: -1
      retry_max_ms: 0
      compaction_batch_size: no
    """)

    assert {:ok, invalid} = Config.load(config_path)

    assert Map.delete(invalid.capture, :collectors) == %{
             enabled: false,
             db_path: Path.join(work_dir, "memory/capture_spool.db"),
             encryption_key_env: nil,
             upload_interval_ms: 5_000,
             batch_size: 100,
             batch_bytes: 524_288,
             spool_max_bytes: 64 * 1024 * 1024,
             spool_max_age_days: 30,
             retry_base_ms: 1_000,
             retry_max_ms: 300_000,
             compaction_batch_size: 100
           }

    File.write!(config_path, """
    agent:
      host_id: host-123
      work_dir: #{work_dir}

    capture:
      batch_size: 101
      batch_bytes: 524289
    """)

    assert {:ok, clamped} = Config.load(config_path)
    assert clamped.capture.batch_size == 100
    assert clamped.capture.batch_bytes == 524_288
  end

  @tag :tmp_dir
  test "capture defaults disabled with the local HTTP listener", %{tmp_dir: tmp_dir} do
    config_path = Path.join(tmp_dir, "agent.yaml")

    File.write!(config_path, """
    agent:
      host_id: host-123
      work_dir: #{Path.join(tmp_dir, "work")}
      http_port: 0
    """)

    assert {:ok, config} = Config.load(config_path)
    refute config.capture.enabled
  end

  @tag :tmp_dir
  test "parses explicit telemetry config and expands dir", %{tmp_dir: tmp_dir} do
    config_path = Path.join(tmp_dir, "agent.yaml")
    telemetry_dir = Path.join(tmp_dir, "trace-files")

    File.write!(config_path, """
    agent:
      machine_name: t430
      hub_url: http://localhost:4220
      host_id: host-123
      token: secret-token
      manifest_path: #{Path.join(tmp_dir, "manifest.json")}
      work_dir: #{Path.join(tmp_dir, "work")}

    telemetry:
      enabled: false
      dir: #{telemetry_dir}
      sync_interval_ms: 250
      sync_batch_size: 8
      retention_days: 3
    """)

    assert {:ok, config} = Config.load(config_path)

    assert config.telemetry == %{
             enabled: false,
             dir: telemetry_dir,
             sync_interval_ms: 250,
             sync_batch_size: 8,
             retention_days: 3
           }
  end

  @tag :tmp_dir
  test "parses explicit memory config and expands db_path", %{tmp_dir: tmp_dir} do
    config_path = Path.join(tmp_dir, "agent.yaml")
    db_path = Path.join(tmp_dir, "memory.db")

    File.write!(config_path, """
    agent:
      machine_name: t430
      hub_url: http://localhost:4220
      host_id: host-123
      token: secret-token
      manifest_path: #{Path.join(tmp_dir, "manifest.json")}
      work_dir: #{Path.join(tmp_dir, "work")}
      http_port: 0

    memory:
      enabled: true
      db_path: #{db_path}
      bound_scope: proj_custom
      local_ttl_days: 30
      sync_interval_ms: 250
      sync_batch_size: 10
      max_attempts: 2
      tombstone_relearn: allow_with_log
      import_profiles:
        x:
          path: /tmp/x
      host_sync:
        enabled: true
    """)

    assert {:ok, config} = Config.load(config_path)

    assert config.memory == %{
             enabled: true,
             db_path: db_path,
             sync_interval_ms: 250,
             sync_batch_size: 10
           }
  end

  @tag :tmp_dir
  test "expands tilde paths from config instead of treating them as relative", %{
    tmp_dir: tmp_dir
  } do
    config_path = Path.join(tmp_dir, "agent.yaml")

    File.write!(config_path, """
    agent:
      machine_name: t430
      hub_url: http://localhost:4220
      host_id: host-123
      token: secret-token
      manifest_path: ~/.local/share/backplane/host_agent/manifest.json
      work_dir: ~/.local/share/backplane/host_agent

    targets:
      - name: agents
        runtime: agent-skills
        path: ~/.local/share/backplane/host_agent/skills
    """)

    assert {:ok, config} = Config.load(config_path)

    assert config.manifest_path ==
             Path.expand("~/.local/share/backplane/host_agent/manifest.json")

    assert config.work_dir == Path.expand("~/.local/share/backplane/host_agent")

    assert [%{path: path}] = config.targets
    assert path == Path.expand("~/.local/share/backplane/host_agent/skills")
  end

  @tag :tmp_dir
  test "computes secure websocket URL for https hubs", %{tmp_dir: tmp_dir} do
    config_path = Path.join(tmp_dir, "agent.yaml")

    File.write!(config_path, """
    agent:
      machine_name: t430
      hub_url: https://example.test/
      host_id: host-123
      token: secret-token
      manifest_path: #{Path.join(tmp_dir, "manifest.json")}
      work_dir: #{Path.join(tmp_dir, "work")}
    """)

    assert {:ok, config} = Config.load(config_path)
    assert config.socket_url == "wss://example.test/host-agent/socket/websocket?host_id=host-123"
  end

  @tag :tmp_dir
  test "loads complete TOML sections and resolves CDP directories beside the config", %{
    tmp_dir: directory
  } do
    path = Path.join(directory, "host_agent.toml")
    work = Path.join(directory, "work")

    File.write!(path, """
    [agent]
    host_id = "toml-host"
    machine_name = "toml-machine"
    hub_url = "https://example.test/"
    token = "toml-fixture-token"
    interval_ms = 12345
    http_bind = "127.0.0.2"
    http_port = 4333
    work_dir = "#{work}"
    manifest_path = "#{work}/manifest.json"

    [memory]
    enabled = false
    sync_batch_size = 17

    [capture]
    enabled = false
    batch_size = 23

    [capture.collectors.git]
    enabled = false
    roots = ["#{directory}"]

    [telemetry]
    enabled = false
    retention_days = 4

    [cdp]
    enabled = true
    port = 9333
    artifact_dir = "./artifacts"
    upload_dir = "~/backplane-test-uploads"
    unknown_setting = "ignored"

    [[targets]]
    name = "toml-agent"
    runtime = "agent-skills"
    path = "#{directory}/skills"
    enabled = false
    """)

    assert {:ok, config} = Config.load(path)
    assert config.host_id == "toml-host"
    assert config.machine_name == "toml-machine"
    assert config.socket_url == "wss://example.test/host-agent/socket/websocket?host_id=toml-host"
    assert config.token == "toml-fixture-token"
    assert config.interval_ms == 12_345
    assert config.http_bind == "127.0.0.2"
    assert config.http_port == 4333
    assert config.work_dir == work
    assert config.manifest_path == Path.join(work, "manifest.json")
    assert config.memory.enabled == false
    assert config.memory.sync_batch_size == 17
    assert config.capture.enabled == false
    assert config.capture.batch_size == 23

    assert config.capture.collectors.git == %{
             enabled: false,
             roots: [directory],
             max_depth: 4,
             max_repos: 500
           }

    assert config.telemetry.enabled == false
    assert config.telemetry.retention_days == 4

    assert config.cdp == %{
             enabled: true,
             port: 9333,
             artifact_dir: Path.join(directory, "artifacts"),
             upload_dir: Path.expand("~/backplane-test-uploads")
           }

    assert [%{name: "toml-agent", runtime: "agent-skills", enabled: false, path: target_path}] =
             config.targets

    assert target_path == Path.join(directory, "skills")
  end

  @tag :tmp_dir
  test "CDP has only supplied known keys and preserves absolute directory semantics in both formats",
       %{tmp_dir: directory} do
    for {extension, body} <- [
          {"toml",
           "[agent]\nhost_id = \"fixture\"\n[cdp]\nenabled = false\nartifact_dir = \"#{directory}/reports\"\n"},
          {"yaml",
           "agent:\n  host_id: fixture\ncdp:\n  enabled: false\n  artifact_dir: #{directory}/reports\n"}
        ] do
      path = Path.join(directory, "host_agent.#{extension}")
      File.write!(path, body)
      assert {:ok, %{cdp: cdp}} = Config.load(path)
      assert cdp == %{enabled: false, artifact_dir: Path.join(directory, "reports")}
    end

    yaml = Path.join(directory, "empty.yaml")
    toml = Path.join(directory, "empty.toml")
    File.write!(yaml, "agent: {}\n")
    File.write!(toml, "[agent]\n")
    assert {:ok, %{cdp: %{}}} = Config.load(yaml)
    assert {:ok, %{cdp: %{}}} = Config.load(toml)
  end

  @tag :tmp_dir
  test "invalid CDP values return field errors without exposing values", %{tmp_dir: directory} do
    path = Path.join(directory, "invalid.toml")

    for {field, value} <- [
          {"enabled", "secret-invalid-bool"},
          {"port", "secret-invalid-port"},
          {"port", 0},
          {"port", 65_536},
          {"port", 9222.0},
          {"artifact_dir", ""},
          {"artifact_dir", "   "},
          {"upload_dir", false}
        ] do
      {:ok, body} =
        Formata.encode(
          %{"agent" => %{"token" => "secret-config-token"}, "cdp" => %{field => value}},
          :toml
        )

      File.write!(path, body)
      assert {:error, {:invalid_cdp, error_field}} = Config.load(path)
      assert Atom.to_string(error_field) == field
      refute inspect(Config.load(path)) =~ "secret"
    end

    File.write!(path, "cdp = \"secret-invalid-section\"\n")
    assert {:error, {:invalid_cdp, :section}} = Config.load(path)
  end

  @tag :tmp_dir
  test "TOML parser and shape errors omit input and credentials", %{tmp_dir: directory} do
    path = Path.join(directory, "malformed.toml")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        File.write!(path, "[agent]\ntoken = \"secret-fixture-token\" invalid\n")
        assert {:error, :invalid_toml} = Config.load(path)
        File.write!(path, "agent = \"secret-fixture-token\"\n")
        assert {:error, :invalid_toml_config} = Config.load(path)
      end)

    refute log =~ "secret-fixture-token"
    refute inspect(Config.load(path)) =~ "secret-fixture-token"
  end

  @tag :tmp_dir
  test "discovers existing global TOML before YAML and keeps explicit path precedence", %{
    tmp_dir: directory
  } do
    System.put_env("XDG_CONFIG_HOME", directory)
    toml = Path.join([directory, "backplane", "host_agent.toml"])
    yaml = Path.join([directory, "backplane", "host_agent.yaml"])
    assert Config.default_path() == yaml
    assert {:error, {:missing, ^yaml}} = Config.load_default()
    assert :ok = Config.write_sample(yaml, host_id: "yaml-default")
    assert Config.default_path() == yaml
    assert :ok = Config.write_sample(toml, host_id: "toml-default")
    assert Config.default_path() == toml
    assert Config.resolved_path() == toml
    assert {:ok, %{host_id: "toml-default"}} = Config.load_default()
    Application.put_env(:backplane_host_agent, :config_path, yaml)
    assert Config.resolved_path() == yaml
    assert {:ok, %{host_id: "yaml-default"}} = Config.load_default()
    missing = Path.join(directory, "explicit.toml")
    System.put_env("BACKPLANE_HOST_AGENT_CONFIG", missing)
    assert Config.resolved_path() == missing
    assert {:error, {:missing, ^missing}} = Config.load_default()
  end

  @tag :tmp_dir
  test "writes escaped, valid and idempotent TOML samples without selecting CDP defaults", %{
    tmp_dir: directory
  } do
    path = Path.join(directory, "host_agent.toml")
    machine = "machine \"quoted\" \\ path"
    work = Path.join(directory, "work \"quoted\" \\ path")

    assert :ok =
             Config.write_sample(path,
               host_id: "toml-sample",
               machine_name: machine,
               work_dir: work
             )

    bytes = File.read!(path)
    assert {:ok, raw} = Formata.decode(bytes, :toml)
    assert raw["agent"]["machine_name"] == machine
    assert raw["agent"]["work_dir"] == work
    assert bytes =~ "# [cdp]"
    assert bytes =~ "# port = 9222"
    assert {:ok, %{host_id: "toml-sample", cdp: %{}}} = Config.load(path)
    assert {:ok, :exists} = Config.write_sample(path, host_id: "other")
    assert File.read!(path) == bytes
  end

  test "default_path uses XDG_CONFIG_HOME when set" do
    System.put_env("XDG_CONFIG_HOME", "/tmp/xdg-test")

    assert Config.default_path() == "/tmp/xdg-test/backplane/host_agent.yaml"
  end

  test "resolved_path honors BACKPLANE_HOST_AGENT_CONFIG override" do
    Application.put_env(:backplane_host_agent, :config_path, "/tmp/development.yaml")
    System.put_env("BACKPLANE_HOST_AGENT_CONFIG", "/tmp/custom.yaml")

    assert Config.resolved_path() == "/tmp/custom.yaml"
  end

  test "resolved_path uses the configured application path when the environment override is absent or empty" do
    Application.put_env(:backplane_host_agent, :config_path, "/tmp/development.yaml")
    assert Config.resolved_path() == "/tmp/development.yaml"

    System.put_env("BACKPLANE_HOST_AGENT_CONFIG", "")
    assert Config.resolved_path() == "/tmp/development.yaml"
  end

  test "resolved_path expands relative application paths" do
    Application.put_env(:backplane_host_agent, :config_path, "_build/backplane/host_agent.yaml")

    assert Config.resolved_path() == Path.expand("_build/backplane/host_agent.yaml")
  end

  test "resolved_path falls back to the global default without a configured application path" do
    System.put_env("XDG_CONFIG_HOME", "/tmp/xdg-fallback")
    assert Config.resolved_path() == "/tmp/xdg-fallback/backplane/host_agent.yaml"

    for config_path <- [nil, ""] do
      Application.put_env(:backplane_host_agent, :config_path, config_path)
      assert Config.resolved_path() == "/tmp/xdg-fallback/backplane/host_agent.yaml"
    end
  end

  @tag :tmp_dir
  test "load_default reads the configured application file", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "development.yaml")
    System.put_env("XDG_CONFIG_HOME", tmp_dir)
    Application.put_env(:backplane_host_agent, :config_path, path)
    File.write!(path, Config.sample_yaml(host_id: "development-host"))

    assert {:ok, %Config{host_id: "development-host", hub_url: "http://localhost:4220"}} =
             Config.load_default()
  end

  @tag :tmp_dir
  test "load_default returns :missing when file does not exist", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "absent.yaml")
    System.put_env("BACKPLANE_HOST_AGENT_CONFIG", path)

    assert {:error, {:missing, ^path}} = Config.load_default()
  end

  @tag :tmp_dir
  test "write_sample creates the file and is idempotent", %{tmp_dir: tmp_dir} do
    path = Path.join([tmp_dir, "config", "host_agent.yaml"])

    assert :ok = Config.write_sample(path)
    assert File.exists?(path)
    assert {:ok, :exists} = Config.write_sample(path)
  end
end
