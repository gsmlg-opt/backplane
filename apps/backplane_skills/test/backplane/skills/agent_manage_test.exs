defmodule Backplane.Skills.AgentManageTest do
  use BackplaneSkills.DataCase, async: false

  import Backplane.SkillArchiveCase

  alias Backplane.Skills
  alias Backplane.Skills.{AgentManage, AgentPlugins, Assignments, Hosts}

  @moduletag :tmp_dir
  @blob_setting "skills.blob.local_root"

  setup %{tmp_dir: tmp_dir} do
    previous_blob_root = Backplane.Settings.get(@blob_setting)
    previous_push_module = Application.get_env(:backplane_skills, :host_agent_channel_push_module)
    previous_timeout = Application.get_env(:backplane_skills, :host_agent_plugin_call_timeout)
    blob_root = Path.join(tmp_dir, "blobs")

    :ets.insert(:backplane_settings, {@blob_setting, blob_root})
    AgentManage.clear()

    on_exit(fn ->
      :ets.insert(:backplane_settings, {@blob_setting, previous_blob_root})
      restore_env(:host_agent_channel_push_module, previous_push_module)
      restore_env(:host_agent_plugin_call_timeout, previous_timeout)
      AgentManage.clear()
    end)
  end

  defmodule FakePluginPush do
    def push(channel, event, payload) do
      send(channel, {:agent_push, event, payload})
      :ok
    end
  end

  test "starts a manager when an agent is created with its initial token" do
    assert {:ok, host, auth_token, token} = Hosts.create_agent_with_token(%{"name" => "t430"})

    assert {:ok, revealed} = Hosts.reveal_auth_token(auth_token)
    assert revealed == token

    assert {:ok, entry} = AgentManage.get_agent(host.id)
    assert entry.host.id == host.id
    assert entry.status == :offline
    assert [%{id: token_id, name: "t430 token"}] = entry.tokens
    assert token_id == auth_token.id

    assert {:ok, authed_host, authed_token} = AgentManage.authenticate(host.id, token)
    assert authed_host.id == host.id
    assert authed_token.id == auth_token.id
  end

  test "bounded snapshots report truncation" do
    for name <- ~w(snapshot-a snapshot-b snapshot-c) do
      assert {:ok, _host, _auth_token, _token} =
               Hosts.create_agent_with_token(%{"name" => name})
    end

    assert %{entries: [_, _], truncated?: true} = AgentManage.list_agents(limit: 2)
    assert %{entries: [_], truncated?: true} = AgentManage.list_agents(limit: 1)
  end

  test "authenticates from the registry token cache without calling the manager" do
    assert {:ok, host, auth_token, token} = Hosts.create_agent_with_token(%{"name" => "t430"})

    assert [{manager_pid, %{host: cached_host, tokens: [cached_token]}}] =
             Registry.lookup(Backplane.Skills.AgentManage.Registry, host.id)

    assert cached_host.id == host.id
    assert cached_token.id == auth_token.id

    :sys.suspend(manager_pid)

    try do
      assert {:ok, authed_host, authed_token} = AgentManage.authenticate(host.id, token)
      assert authed_host.id == host.id
      assert authed_token.id == auth_token.id
    after
      :sys.resume(manager_pid)
    end
  end

  test "preserves bounded memory telemetry and last known config on disconnect" do
    {:ok, host, auth_token, _} = Hosts.create_agent_with_token(%{"name" => "memory-report"})
    :ok = AgentManage.register_connection(host, auth_token, self(), %{})

    memory = %{
      "status" => "available",
      "outbox_pending" => 3,
      "outbox_failed" => 1,
      "local_records" => 7,
      "last_sync_at" => "2026-10-20T01:00:00Z",
      "last_error" => "sync: boom"
    }

    assert :ok = AgentManage.update_runtime(host.id, %{"memory" => memory})

    assert :ok =
             AgentManage.report_config(host.id, %{
               "memory" => %{"enabled" => true, "api_key" => "hidden-secret"},
               "agent" => %{"token" => "hidden-token"},
               "local_settings_applied_at" => "2026-10-20T01:00:00Z"
             })

    assert {:ok, entry} = AgentManage.get_agent(host.id)
    assert entry.runtime.memory == memory
    assert %DateTime{} = entry.config_reported_at
    refute inspect(entry.config) =~ "hidden-"
    :ok = AgentManage.disconnect(host.id)
    assert {:ok, offline} = AgentManage.get_agent(host.id)
    assert offline.status == :offline
    assert offline.runtime.memory == memory
    assert offline.config_reported_at == entry.config_reported_at
    assert :ok = AgentManage.register_connection(host, auth_token, self(), %{})
    assert :ok = AgentManage.update_runtime(host.id, %{})
    assert {:ok, refreshed} = AgentManage.get_agent(host.id)
    refute Map.has_key?(refreshed.runtime, :memory)
  end

  test "reports bounded memory settings and drops removed or unknown keys" do
    {:ok, host, auth_token, _} = Hosts.create_agent_with_token(%{"name" => "current-sync-report"})
    :ok = AgentManage.register_connection(host, auth_token, self(), %{})

    assert :ok =
             AgentManage.report_config(host.id, %{
               "memory" => %{
                 "enabled" => true,
                 "db_path" => "/tmp/current-memory.db",
                 "sync_interval_ms" => 5_000,
                 "sync_batch_size" => 50,
                 "api_key" => "hidden-memory-secret",
                 "bound_scope" => "proj_local",
                 "host_sync" => %{"enabled" => true, "token" => "hidden-sync-token"}
               },
               "agent" => %{"token" => "hidden-agent-token"},
               "capture" => %{"db_path" => String.duplicate("x", 4_097)}
             })

    assert {:ok, entry} = AgentManage.get_agent(host.id)

    assert entry.config["memory"] == %{
             "enabled" => true,
             "db_path" => "/tmp/current-memory.db",
             "sync_interval_ms" => 5_000,
             "sync_batch_size" => 50
           }

    assert entry.config["agent"]["token"] == "REDACTED"
    assert entry.config["capture"] == %{}
    refute inspect(entry.config) =~ "hidden-"
  end

  test "rejects malformed oversized and content-bearing memory telemetry" do
    {:ok, host, auth_token, _} =
      Hosts.create_agent_with_token(%{"name" => "invalid-memory-report"})

    :ok = AgentManage.register_connection(host, auth_token, self(), %{})

    for memory <- [
          [],
          %{"local_records" => -1},
          %{"outbox_pending" => 1.5},
          %{"last_error" => 5},
          %{"last_sync_at" => "not-a-time"},
          %{"last_failed_error" => 5},
          %{"local_records" => String.duplicate("9", 40_000)}
        ] do
      assert {:error, :invalid_payload} =
               AgentManage.update_runtime(host.id, %{"memory" => memory})
    end

    assert :ok =
             AgentManage.update_runtime(host.id, %{
               "memory" => %{"status" => "unavailable", "outbox_pending" => nil}
             })

    assert :ok = AgentManage.update_runtime(host.id, %{"memory" => %{"status" => "disabled"}})

    assert {:error, :invalid_payload} =
             AgentManage.report_config(host.id, %{"memory" => String.duplicate("x", 40_000)})
  end

  test "drops unknown memory keys instead of rejecting the report" do
    {:ok, host, auth_token, _} = Hosts.create_agent_with_token(%{"name" => "rolling-upgrade"})
    :ok = AgentManage.register_connection(host, auth_token, self(), %{})

    assert :ok =
             AgentManage.update_runtime(host.id, %{
               "memory" => %{
                 "status" => "available",
                 "outbox_failed" => 1,
                 "last_failed_error" => "invalid: kind is invalid",
                 "partitions" => [],
                 "future_field" => %{"content" => "secret"}
               }
             })

    assert {:ok, entry} = AgentManage.get_agent(host.id)

    assert entry.runtime.memory == %{
             "status" => "available",
             "outbox_failed" => 1,
             "last_failed_error" => "invalid: kind is invalid"
           }
  end

  test "truncates an over-long memory last_error instead of rejecting the report" do
    {:ok, host, auth_token, _} = Hosts.create_agent_with_token(%{"name" => "long-error"})
    :ok = AgentManage.register_connection(host, auth_token, self(), %{})
    long = String.duplicate("é", 3_000)

    assert :ok =
             AgentManage.update_runtime(host.id, %{
               "memory" => %{
                 "status" => "available",
                 "last_error" => long,
                 "last_failed_error" => long
               }
             })

    assert {:ok, entry} = AgentManage.get_agent(host.id)

    for key <- ~w(last_error last_failed_error) do
      error = entry.runtime.memory[key]
      assert byte_size(error) <= 1_000
      assert String.valid?(error)
      assert String.ends_with?(error, "…")
    end
  end

  test "records live connection IP, runtime, config, and channel exits" do
    assert {:ok, host, auth_token, _token} = Hosts.create_agent_with_token(%{"name" => "t430"})

    pid =
      spawn(fn ->
        receive do
          :stop -> :ok
          _ -> :ok
        end
      end)

    metadata = %{connect_ip: "203.0.113.10", connect_ip_source: "x-real-ip"}
    assert :ok = AgentManage.register_connection(host, auth_token, pid, metadata)

    assert :ok =
             AgentManage.update_runtime(host.id, %{
               "status" => "syncing",
               "agent_version" => "0.3.0",
               "targets" => [%{"name" => "agents"}],
               "metadata" => %{"otp_release" => "28"},
               "capture" => %{
                 "connection_state" => "connected",
                 "spool_depth" => 3,
                 "spool_bytes" => 4096,
                 "oldest_event_age_ms" => 7000,
                 "captured_count" => 12,
                 "redacted_count" => 4,
                 "rejected_count" => 2,
                 "retry_count" => 1,
                 "dead_letter_count" => 1,
                 "upload_latency_ms" => 14,
                 "ack_latency_ms" => 9
               }
             })

    assert :ok =
             AgentManage.report_config(host.id, %{
               "agent" => %{"machine_name" => "t430"}
             })

    assert {:ok, entry} = AgentManage.get_agent(host.id)
    assert entry.status == :online
    assert entry.connect_ip == "203.0.113.10"
    assert entry.connect_ip_source == "x-real-ip"
    assert entry.auth_token_id == auth_token.id
    assert entry.runtime.agent_version == "0.3.0"
    assert entry.runtime.targets == [%{"name" => "agents"}]
    assert entry.runtime.metadata == %{"otp_release" => "28"}
    assert entry.runtime.capture["spool_depth"] == 3
    assert %DateTime{} = entry.last_heartbeat_at
    refute Map.has_key?(entry.runtime.capture, "payload")
    assert entry.config["agent"]["machine_name"] == "t430"

    assert :ok =
             AgentManage.update_runtime(host.id, %{
               "capture" => %{
                 "connection_state" => "disconnected",
                 "spool_depth" => nil,
                 "spool_bytes" => nil,
                 "oldest_event_age_ms" => nil,
                 "age_warning" => nil,
                 "captured_count" => nil,
                 "redacted_count" => nil,
                 "rejected_count" => nil,
                 "retry_count" => nil,
                 "dead_letter_count" => nil,
                 "upload_latency_ms" => nil,
                 "ack_latency_ms" => nil
               }
             })

    assert {:error, :invalid_payload} =
             AgentManage.update_runtime(host.id, %{
               "capture" => %{"payload" => "must not cross the heartbeat boundary"}
             })

    assert {:error, :invalid_payload} =
             AgentManage.update_runtime(host.id, %{
               "metadata" => %{"payload" => "must not cross the heartbeat boundary"}
             })

    for invalid_version <- ["", %{"payload" => "content"}, ["0.3.0"], String.duplicate("v", 129)] do
      assert {:error, :invalid_payload} =
               AgentManage.update_runtime(host.id, %{"agent_version" => invalid_version})
    end

    send(pid, :stop)

    assert eventually(fn ->
             case AgentManage.get_agent(host.id) do
               {:ok,
                %{
                  status: :offline,
                  last_heartbeat_at: %DateTime{},
                  runtime: %{agent_version: "0.3.0", capture: %{"spool_depth" => nil}}
                }} ->
                 true

               _ ->
                 false
             end
           end)
  end

  test "keeps retained capture visibly stale until a fresh capture heartbeat arrives" do
    assert {:ok, host, auth_token, _token} =
             Hosts.create_agent_with_token(%{"name" => "capture-reconnect"})

    first_channel = spawn(fn -> Process.sleep(:infinity) end)
    replacement_channel = spawn(fn -> Process.sleep(:infinity) end)

    on_exit(fn ->
      Process.exit(first_channel, :kill)
      Process.exit(replacement_channel, :kill)
    end)

    assert :ok = AgentManage.register_connection(host, auth_token, first_channel, %{})

    assert :ok =
             AgentManage.update_runtime(host.id, %{
               "agent_version" => "0.3.0",
               "channel_rtt_ms" => 0,
               "capture" => %{"connection_state" => "connected", "spool_depth" => 4}
             })

    assert {:ok, %{last_heartbeat_at: last_heartbeat_at, runtime: %{channel_rtt_ms: 0}}} =
             AgentManage.get_agent(host.id)

    assert :ok = AgentManage.register_connection(host, auth_token, replacement_channel, %{})

    assert {:error, :not_connected} =
             AgentManage.update_runtime(host.id, %{"channel_rtt_ms" => 9}, first_channel)

    inventory = %{"directories" => [], "truncated" => false}

    assert {:error, :not_connected} =
             AgentManage.report_skill_inventory(host.id, inventory, first_channel)

    assert :ok = AgentManage.report_skill_inventory(host.id, inventory, replacement_channel)

    assert {:ok,
            %{
              status: :online,
              last_heartbeat_at: ^last_heartbeat_at,
              runtime: runtime
            }} = AgentManage.get_agent(host.id)

    assert %{capture: %{"connection_state" => "disconnected", "spool_depth" => 4}} = runtime
    refute Map.has_key?(runtime, :channel_rtt_ms)
    assert :ok = AgentManage.update_runtime(host.id, %{"agent_version" => "0.2.0"})
    assert {:ok, %{runtime: runtime}} = AgentManage.get_agent(host.id)
    refute Map.has_key?(runtime, :capture)
  end

  test "config calls belong to the admitting channel and a replacement renegotiates support" do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "config-file-host"})
    assert {:error, :not_connected} = AgentManage.read_config_file(host.id)
    :ok = AgentManage.register_connection(host, token, self(), %{config_file_supported: true})

    read = Task.async(fn -> AgentManage.read_config_file(host.id) end)

    assert_receive {:agent_push, "config_file_request",
                    %{"operation" => "read", "call_id" => call_id}}

    assert {:error, :not_connected} =
             Task.async(fn -> AgentManage.complete_config_file(host.id, call_id, %{}) end)
             |> Task.await()

    assert :ok = AgentManage.register_connection(host, token, self(), %{})
    assert {:error, :not_connected} = Task.await(read)
    assert {:error, :not_found} = AgentManage.complete_config_file(host.id, call_id, %{})
    assert {:ok, %{config_file_supported: false}} = AgentManage.get_agent(host.id)
    assert {:error, :unsupported} = AgentManage.read_config_file(host.id)

    assert {:error, :too_large} =
             AgentManage.write_config_file(host.id, "rev", String.duplicate("a", 65_537))
  end

  test "the inventory limit applies across all reported directories" do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "inventory-limit"})
    :ok = AgentManage.register_connection(host, token, self(), %{})
    limit = AgentManage.skill_inventory_limit()
    rows = for i <- 1..limit, do: %{"name" => "skill-#{i}", "managed" => false}
    first = %{"path" => "/first", "status" => "available", "skills" => rows}
    other = %{"path" => "/other", "status" => "available", "skills" => [hd(rows)]}
    inventory = %{"directories" => [first], "truncated" => false}

    assert :ok = AgentManage.report_skill_inventory(host.id, inventory, self())

    assert {:error, :invalid_payload} =
             AgentManage.report_skill_inventory(
               host.id,
               %{inventory | "directories" => [first, other]},
               self()
             )
  end

  test "refresh and sync negotiate independently of bulk actions and serialize per host" do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "skill-controls"})
    refresh = %{"operation" => "refresh"}
    sync = %{"operation" => "sync"}

    :ok = AgentManage.register_connection(host, token, self(), %{skill_actions_supported: true})
    assert {:error, :unsupported} = AgentManage.skill_action_request(host.id, refresh)

    :ok = AgentManage.register_connection(host, token, self(), %{skill_controls_supported: true})

    assert {:ok, %{skill_controls_supported: true, skill_inventory: nil}} =
             AgentManage.get_agent(host.id)

    pending = Task.async(fn -> AgentManage.skill_action_request(host.id, refresh) end)

    assert_receive {:agent_push, "skill_action_request",
                    %{"call_id" => id, "operation" => "refresh"}}

    assert {:error, :busy} = AgentManage.skill_action_request(host.id, sync)
    :ok = AgentManage.complete_skill_action(host.id, id, %{"ok" => true, "result" => %{}})
    assert {:ok, %{}} = Task.await(pending)

    pending = Task.async(fn -> AgentManage.skill_action_request(host.id, sync) end)

    assert_receive {:agent_push, "skill_action_request",
                    %{"call_id" => id, "operation" => "sync"}}

    :ok =
      AgentManage.complete_skill_action(host.id, id, %{
        "ok" => true,
        "result" => %{"installed" => -1}
      })

    assert {:error, :invalid_response} = Task.await(pending)

    pending = Task.async(fn -> AgentManage.skill_action_request(host.id, sync) end)
    assert_receive {:agent_push, "skill_action_request", %{"call_id" => id}}
    :ok = AgentManage.register_connection(host, token, self(), %{})
    assert {:error, :not_connected} = Task.await(pending)
    assert {:error, :not_found} = AgentManage.complete_skill_action(host.id, id, %{})
    assert {:error, :unsupported} = AgentManage.skill_action_request(host.id, sync)
  end

  test "installed skill actions use the current connection's inventory and prune only confirmed rows" do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "installed-skills"})
    request = %{"operation" => "delete", "path" => "/one", "name" => "example"}
    :ok = AgentManage.register_connection(host, token, self(), %{})
    assert {:error, :unsupported} = AgentManage.skill_action_request(host.id, request)
    :ok = AgentManage.register_connection(host, token, self(), %{skill_actions_supported: true})
    rows = for name <- ["example", "other"], do: %{"name" => name, "managed" => false}

    directories =
      for root <- ["/one", "/alias", "/other"],
          do: %{"path" => root, "status" => "available", "skills" => rows}

    inventory = %{"directories" => directories, "truncated" => false}
    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())

    assert {:error, :not_reported} =
             AgentManage.skill_action_request(host.id, %{request | "name" => "unknown"})

    assert {:error, :invalid_request} =
             AgentManage.skill_action_request(host.id, %{request | "name" => "../example"})

    pending = Task.async(fn -> AgentManage.skill_action_request(host.id, request) end)
    assert_receive {:agent_push, "skill_action_request", %{"call_id" => stale_call}}
    :ok = AgentManage.register_connection(host, token, self(), %{skill_actions_supported: true})
    assert {:error, :not_connected} = Task.await(pending)
    success = %{"ok" => true, "result" => %{}}
    assert {:error, :not_found} = AgentManage.complete_skill_action(host.id, stale_call, success)
    assert {:error, :not_reported} = AgentManage.skill_action_request(host.id, request)

    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    pending = Task.async(fn -> AgentManage.skill_action_request(host.id, request) end)
    assert_receive {:agent_push, "skill_action_request", %{"call_id" => id}}

    assert {:error, :not_connected} =
             Task.await(
               Task.async(fn ->
                 AgentManage.complete_skill_action(host.id, id, success)
               end)
             )

    aliases = [
      %{"path" => "/alias", "name" => "example"},
      %{"path" => "/other", "name" => "other"}
    ]

    :ok =
      AgentManage.complete_skill_action(host.id, id, %{
        "ok" => true,
        "result" => %{"removed" => aliases}
      })

    assert {:ok,
            %{
              "removed" => [
                %{"path" => "/one", "name" => "example"},
                %{"path" => "/alias", "name" => "example"}
              ]
            }} =
             Task.await(pending)

    assert {:ok, %{skill_inventory: %{"directories" => [first, second, third]}}} =
             AgentManage.get_agent(host.id)

    assert first["skills"] == second["skills"]
    assert first["skills"] == [%{"name" => "other", "managed" => false}]
    assert third["skills"] == rows
    assert {:error, :not_found} = AgentManage.complete_skill_action(host.id, id, success)
  end

  test "plugin actions run through the connected host-agent channel" do
    Application.put_env(:backplane_skills, :host_agent_channel_push_module, FakePluginPush)
    Application.put_env(:backplane_skills, :host_agent_plugin_call_timeout, 250)

    assert {:ok, host, auth_token, _token} = Hosts.create_agent_with_token(%{"name" => "t430"})
    assert :ok = AgentManage.register_connection(host, auth_token, self(), %{})
    assert {:ok, entry} = AgentManage.get_agent(host.id)

    task =
      Task.async(fn ->
        AgentPlugins.install(entry, %{
          "plugin" => "memory",
          "runtime" => "hermes",
          "force" => "true"
        })
      end)

    assert_receive {:agent_push, "plugin_call",
                    %{
                      "call_id" => call_id,
                      "name" => "host_agent::install_plugin",
                      "arguments" => %{
                        "plugin" => "memory",
                        "runtime" => "hermes",
                        "force" => true
                      }
                    }}

    status = %{"plugin" => "memory", "runtime" => "hermes", "installed" => true}

    assert :ok =
             AgentManage.complete_plugin_call(host.id, call_id, %{
               "ok" => true,
               "result" => status
             })

    assert {:ok, ^status} = Task.await(task)
  end

  test "refreshes cached token hashes when agent tokens change" do
    assert {:ok, host, first_token, first_plaintext} =
             Hosts.create_agent_with_token(%{"name" => "t430"})

    assert {:ok, second_token, second_plaintext} =
             Hosts.create_auth_token_for_agent(host, %{"name" => "backup"})

    assert {:ok, _host, authed_first} = AgentManage.authenticate(host.id, first_plaintext)
    assert {:ok, _host, authed_second} = AgentManage.authenticate(host.id, second_plaintext)
    assert authed_first.id == first_token.id
    assert authed_second.id == second_token.id
  end

  test "Hermes repairs use a separate host tool and never fall back to install" do
    Application.put_env(:backplane_skills, :host_agent_channel_push_module, FakePluginPush)
    {:ok, host, auth_token, _token} = Hosts.create_agent_with_token(%{"name" => "repair-hermes"})
    :ok = AgentManage.register_connection(host, auth_token, self(), %{})

    task = Task.async(fn -> AgentPlugins.repair_on_host(host.id, "hermes") end)

    assert_receive {:agent_push, "plugin_call",
                    %{
                      "call_id" => call_id,
                      "name" => "host_agent::repair_plugin",
                      "arguments" => %{"plugin" => "memory", "runtime" => "hermes"}
                    }}

    :ok =
      AgentManage.complete_plugin_call(host.id, call_id, %{
        "ok" => false,
        "error" => "{:unknown_tool, \"host_agent::repair_plugin\"}"
      })

    assert {:error, _} = Task.await(task)
    refute_receive {:agent_push, "plugin_call", %{"name" => "host_agent::install_plugin"}}
    assert {:error, :unsupported_repair} = AgentPlugins.repair_on_host(host.id, "codex")
    refute_receive {:agent_push, "plugin_call", _}
  end

  test "serves assigned skill archive bundles over manager chunks", %{tmp_dir: tmp_dir} do
    archive_path =
      create_archive!(
        tmp_dir,
        [
          {"repo-review/SKILL.md", skill_md(name: "Repo Review")},
          {"repo-review/meta.json", Formata.JSON.encode!(%{"slug" => "repo-review"})}
        ],
        name: "repo-review.tar.gz"
      )

    assert {:ok, skill} = Skills.ingest_archive(archive_path, [])
    assert {:ok, host, _auth_token, _token} = Hosts.create_agent_with_token(%{"name" => "t430"})
    assert {:ok, _assignment} = Assignments.assign_skill(host, skill, %{"targets" => ["agents"]})

    assert {:ok, first_chunk} = AgentManage.skill_bundle_chunk(host.id, "repo-review", 0, 16)
    assert first_chunk["slug"] == "repo-review"
    assert first_chunk["checksum"] == skill.content_hash
    assert first_chunk["chunk_index"] == 0
    assert first_chunk["chunk_count"] > 1
    assert first_chunk["encoding"] == "base64"

    decoded =
      0..(first_chunk["chunk_count"] - 1)
      |> Enum.map(fn chunk_index ->
        assert {:ok, chunk} = AgentManage.skill_bundle_chunk(host.id, skill.id, chunk_index, 16)
        Base.decode64!(chunk["data"])
      end)
      |> IO.iodata_to_binary()

    assert decoded == File.read!(archive_path)
    assert {:error, :chunk_not_found} = AgentManage.skill_bundle_chunk(host.id, skill.id, 999, 16)

    for size <- [49_151, 49_152] do
      assert {:ok, %{"protocol" => "skill_bundle.v2", "encoding" => "binary", "data" => ^decoded}} =
               AgentManage.skill_bundle_chunk(
                 host.id,
                 skill.id,
                 0,
                 size,
                 skill.content_hash,
                 "skill_bundle.v2"
               )
    end

    assert {:error, :invalid_bundle_chunk} =
             AgentManage.skill_bundle_chunk(
               host.id,
               skill.id,
               0,
               49_153,
               skill.content_hash,
               "skill_bundle.v2"
             )

    assert {:error, :bundle_changed} =
             AgentManage.skill_bundle_chunk(
               host.id,
               skill.id,
               0,
               49_152,
               "previous",
               "skill_bundle.v2"
             )
  end

  defp eventually(fun, attempts \\ 20)

  defp eventually(fun, attempts) when attempts > 0 do
    case fun.() do
      true ->
        true

      _ ->
        Process.sleep(10)
        eventually(fun, attempts - 1)
    end
  end

  defp eventually(_fun, 0), do: false

  defp restore_env(key, nil), do: Application.delete_env(:backplane_skills, key)
  defp restore_env(key, value), do: Application.put_env(:backplane_skills, key, value)
end
