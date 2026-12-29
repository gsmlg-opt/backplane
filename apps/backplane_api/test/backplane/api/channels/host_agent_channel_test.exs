defmodule Backplane.Api.HostAgentChannelTest do
  use Backplane.Api.ChannelCase, async: false

  import ExUnit.CaptureLog
  import Backplane.SkillArchiveCase
  import Ecto.Query

  alias Backplane.Repo
  alias Backplane.Diagnostics.Sources, as: DiagnosticsSources
  alias Backplane.DiagnosticsClient.{Envelope, Receipt}
  alias Backplane.AgentTraces.Event
  alias Backplane.MCP.HostAgentProxy
  alias Backplane.Memory.Events.Event, as: MemoryEvent
  alias Backplane.Memory.Ingest.EventValidator
  alias Backplane.Registry.ToolRegistry
  alias Backplane.Skills
  alias Backplane.Skills.AgentMcpServers
  alias Backplane.Skills.{AgentManage, AgentPlugins, Assignments, HostStatus, Hosts}
  alias Backplane.Api.HostAgentSocket

  @moduletag :tmp_dir
  @blob_setting "skills.blob.local_root"

  setup %{tmp_dir: tmp_dir} do
    previous_blob_root = Backplane.Settings.get(@blob_setting)
    blob_root = Path.join(tmp_dir, "blobs")

    :ets.insert(:backplane_settings, {@blob_setting, blob_root})
    AgentManage.clear()

    on_exit(fn ->
      :ets.insert(:backplane_settings, {@blob_setting, previous_blob_root})
      AgentManage.clear()
    end)

    {host, auth_token, token} = create_agent_with_token!("channel-host")

    assert {:ok, socket} =
             connect(HostAgentSocket, %{"host_id" => host.id},
               connect_info: %{
                 x_headers: [{"x-backplane-host-token", token}]
               }
             )

    %{host: host, auth_token: auth_token, token: token, socket: socket}
  end

  test "joins only its own host topic", %{host: host, socket: socket} do
    assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})
    assert {:ok, %{host: connected_host}} = AgentManage.get_agent(host.id)
    assert connected_host.id == host.id

    assert {:error, %{reason: "unauthorized"}} =
             subscribe_and_join(socket, "host_agent:00000000-0000-0000-0000-000000000000", %{})
  end

  test "only the assigned active host receives the MCP reload", %{
    host: host,
    auth_token: token,
    socket: socket
  } do
    assert {:ok, _, _socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})
    AgentMcpServers.request_reload(Ecto.UUID.generate())
    refute_push("reload_mcp", _)
    AgentMcpServers.request_reload(host.id)
    assert_push("reload_mcp", %{})

    assert {:ok, _} = Hosts.revoke_auth_token_for_agent(host, token.id)
    AgentMcpServers.request_reload(host.id)
    refute_push("reload_mcp", _)
  end

  test "join reply has no memory partition keys", %{host: host, socket: socket} do
    assert {:ok, reply, _socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    assert reply == %{}
  end

  test "negotiates authorized diagnostics, validates batches, and rechecks the assigned token", %{
    host: host,
    auth_token: token,
    socket: socket
  } do
    scopes = Application.get_env(:backplane_api, :host_agent_scopes)

    on_exit(fn ->
      if scopes do
        Application.put_env(:backplane_api, :host_agent_scopes, scopes)
      else
        Application.delete_env(:backplane_api, :host_agent_scopes)
      end
    end)

    Application.put_env(:backplane_api, :host_agent_scopes, ["*"])
    assert {:ok, %{}, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})
    ref = push(socket, "diagnostics_capabilities", %{})
    assert_reply(ref, :error, %{"code" => "unauthorized"})

    Application.put_env(:backplane_api, :host_agent_scopes, ["host_agent.diagnostics.write"])
    ref = push(socket, "diagnostics_capabilities", %{})
    assert_reply(ref, :ok, %{"protocol" => "host_diagnostics.v1", "max_bytes" => 524_288})

    {:ok, source} =
      DiagnosticsSources.register(host.id, %{id: "diag-#{host.id}", application: "sigma"})

    event = %{
      "schema_version" => 1,
      "event_type" => "exception",
      "event_id" => "test-event",
      "source_id" => source.id,
      "producer_epoch" => "boot",
      "source_sequence" => 1,
      "application" => "sigma",
      "occurred_at" => "2026-11-28T03:04:05Z",
      "quality" => %{"redaction_policy_version" => 1}
    }

    {:ok, _, digest} = Envelope.seal(event)
    item = Receipt.entry(event, digest)
    batch = Receipt.batch(:remote, "batch", [item])
    ref = push(socket, "diagnostics_sync", batch)

    assert_reply(ref, :ok, %{"level" => "remote_durable", "receipts" => [%{"status" => "stored"}]})

    ref =
      push(
        socket,
        "diagnostics_sync",
        Receipt.batch(:remote, "oversize", [String.duplicate("x", 512 * 1024)])
      )

    assert_reply(ref, :error, %{"code" => "batch_too_large"})

    assert {:ok, _} = Hosts.revoke_auth_token_for_agent(host, token.id)
    ref = push(socket, "diagnostics_sync", batch)
    assert_reply(ref, :error, %{"code" => "unauthorized", "retryable" => false})
  end

  test "revoking an assigned token denies the already joined channel", %{
    host: host,
    auth_token: token,
    socket: socket
  } do
    assert {:ok, _, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})
    ref = push(socket, "mcp_tools_list", %{})
    assert_reply(ref, :ok, %{"ok" => true})
    assert {:ok, _} = Hosts.revoke_auth_token_for_agent(host, token.id)

    for event <- ~w(mcp_tools_list mcp_tool_call memory_events) do
      ref = push(socket, event, %{"name" => "memory::search", "arguments" => %{}})
      assert_reply(ref, :error, %{"code" => "unauthorized", "retryable" => false})
    end
  end

  test "retired memory partition events are unsupported", %{host: host, socket: socket} do
    assert {:ok, _, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    for event <-
          ~w(memory_call memory_sync memory_next memory_ack memory_import_batch memory_access_refresh) do
      ref = push(socket, event, %{"method" => "stats", "arguments" => %{}})
      assert_reply(ref, :error, %{"code" => "unsupported_protocol", "retryable" => false})
    end
  end

  test "revocation between socket authentication and join rejects cached credentials", %{
    host: host,
    auth_token: token,
    socket: socket
  } do
    assert {:ok, _} = Hosts.revoke_auth_token_for_agent(host, token.id)

    assert {:error, %{reason: "unauthorized"}} =
             subscribe_and_join(socket, "host_agent:#{host.id}", %{})
  end

  test "memory_events are ingested", %{
    host: host,
    socket: socket
  } do
    Application.delete_env(:backplane_api, :host_event_ingest_adapter)

    assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    ref = push_memory_events(socket, host, "batch-no-scope", captured_memory_event(host, 1))
    assert_reply(ref, :ok, %{"results" => [%{"status" => "accepted"}]})

    assert [%MemoryEvent{host_id: host_id}] =
             Repo.all(from(event in MemoryEvent, where: event.host_id == ^host.id))

    assert host_id == host.id
  end

  test "real channel capture keeps the host identity across assigned token rotation", %{
    host: host,
    auth_token: token_a_record,
    token: token_a,
    socket: token_a_socket
  } do
    Application.delete_env(:backplane_api, :host_event_ingest_adapter)

    assert {:ok, _reply, token_a_socket} =
             subscribe_and_join(token_a_socket, "host_agent:#{host.id}", %{})

    first = captured_memory_event(host, 1)
    first_ref = push_memory_events(token_a_socket, host, "batch-token-a", first)
    assert_reply(first_ref, :ok, %{"results" => [%{"status" => "accepted"}]})

    assert {:ok, token_b_record, token_b} =
             Hosts.create_auth_token_for_agent(host, %{"name" => "rotated token"})

    assert {:ok, _revoked} = Hosts.revoke_auth_token_for_agent(host, token_a_record.id)

    assert :error =
             connect(HostAgentSocket, %{"host_id" => host.id},
               connect_info: %{x_headers: [{"x-backplane-host-token", token_a}]}
             )

    assert {:ok, token_b_socket} =
             connect(HostAgentSocket, %{"host_id" => host.id},
               connect_info: %{x_headers: [{"x-backplane-host-token", token_b}]}
             )

    assert token_b_socket.assigns.auth_token.id == token_b_record.id

    assert {:ok, _reply, token_b_socket} =
             subscribe_and_join(token_b_socket, "host_agent:#{host.id}", %{})

    second = captured_memory_event(host, 2)
    second_ref = push_memory_events(token_b_socket, host, "batch-token-b", second)
    assert_reply(second_ref, :ok, %{"results" => [%{"status" => "accepted"}]})

    events = Repo.all(from(event in MemoryEvent, where: event.host_id == ^host.id))
    assert length(events) == 2
    assert Enum.all?(events, &(&1.client_id == "caller-controlled-client"))

    assert MapSet.new(events, & &1.ingest_auth_token_id) ==
             MapSet.new([token_a_record.id, token_b_record.id])
  end

  test "heartbeat updates live runtime state only", %{host: host, socket: socket} do
    assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    ref =
      push(socket, "heartbeat", %{
        "status" => "syncing",
        "agent_version" => "0.3.0",
        "channel_rtt_ms" => 12,
        "targets" => [%{"name" => "agents"}]
      })

    assert_reply(ref, :ok, %{"ok" => true})

    assert {:ok, %{runtime: runtime}} = AgentManage.get_agent(host.id)
    assert runtime.status == "syncing"
    assert runtime.channel_rtt_ms == 12
    assert runtime.agent_version == "0.3.0"
    assert runtime.targets == [%{"name" => "agents"}]
    assert Hosts.get_host(host.id).name == "channel-host"

    for payload <- [%{}, %{"channel_rtt_ms" => -1}] do
      ref = push(socket, "heartbeat", payload)
      assert_reply(ref, :ok, %{"ok" => true})
      assert {:ok, %{runtime: runtime}} = AgentManage.get_agent(host.id)
      refute Map.has_key?(runtime, :channel_rtt_ms)
    end
  end

  test "heartbeat replies with an error for invalid targets", %{host: host, socket: socket} do
    assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    ref = push(socket, "heartbeat", %{"targets" => "not-a-list"})
    assert_reply(ref, :error, %{"reason" => "invalid_payload"})
  end

  test "config_report stores the latest runtime config", %{host: host, socket: socket} do
    assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    ref =
      push(socket, "config_report", %{
        "agent" => %{"machine_name" => "channel-host"},
        "targets" => [%{"name" => "agents", "path" => "/tmp/skills"}]
      })

    assert_reply(ref, :ok, %{"ok" => true, "capture_policy" => policy})

    assert policy == %{
             "protocol" => "capture_policy.v1",
             "batch_size" => Backplane.Memory.Config.host_batch_max_events(),
             "batch_bytes" => Backplane.Memory.Config.host_batch_max_bytes(),
             "spool_max_bytes" => Backplane.Memory.Config.host_spool_max_bytes(),
             "spool_max_age_days" => Backplane.Memory.Config.host_spool_max_age_days()
           }

    assert {:ok, %{config: config}} = AgentManage.get_agent(host.id)
    assert config["agent"]["machine_name"] == "channel-host"
  end

  test "config_report rejects malformed payloads", %{host: host, socket: socket} do
    assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    ref = push(socket, "config_report", "not-a-map")
    assert_reply(ref, :error, %{"reason" => "invalid_payload"})
  end

  test "get_desired replies with JSON-shaped desired state for no assignments", %{
    host: host,
    socket: socket
  } do
    assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    ref = push(socket, "get_desired", %{})
    host_id = host.id

    assert_reply(ref, :ok, %{
      "schema_version" => 2,
      "skills" => [],
      "mcp_servers" => [],
      "host" => %{"id" => ^host_id, "name" => "channel-host"}
    })

    assert {:ok, _host} =
             AgentMcpServers.select_for_host(host, ["builtin:cdp"])

    ref = push(socket, "get_desired", %{})

    assert_reply(ref, :ok, %{
      "native_mcp_prefixes" => ["cdp"]
    })
  end

  test "get_desired reflects changes to MCP tool name compatibility", %{
    host: host,
    socket: socket
  } do
    key = "mcp.tool_name_compatibility.enabled"
    previous = Backplane.Settings.get(key)
    on_exit(fn -> :ets.insert(:backplane_settings, {key, previous}) end)

    assert {:ok, _, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    for enabled <- [true, false] do
      :ets.insert(:backplane_settings, {key, enabled})
      ref = push(socket, "get_desired", %{"skill_directories" => true})
      assert_reply(ref, :ok, %{"mcp_tool_name_compatibility" => ^enabled})
    end
  end

  test "negotiates the default, single, multiple, and empty skill deployment roots", %{
    host: host,
    socket: socket
  } do
    {:ok, _, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    ref = push(socket, "get_desired", %{})
    assert_reply(ref, :ok, legacy)
    refute Map.has_key?(legacy, "skill_directory")
    refute Map.has_key?(legacy, "skill_directories")

    ref = push(socket, "get_desired", %{"skill_directories" => true})
    assert_reply(ref, :ok, %{"skill_directories" => ["~/.agents/skills"]})

    for directories <- [["~/.agents/skills"], ["/first", "/second"], []] do
      {:ok, _} =
        Backplane.Skills.HostSkillSelection.put(host, %{
          "mode" => "all",
          "directories" => directories
        })

      ref = push(socket, "get_desired", %{"skill_directories" => true})
      assert_reply(ref, :ok, %{"skill_directories" => ^directories})

      ref = push(socket, "get_desired", %{})

      if directories == ["~/.agents/skills"] do
        assert_reply(ref, :ok, %{"skill_directory" => "~/.agents/skills"})
      else
        assert_reply(ref, :error, %{"reason" => "skill_directories_unsupported"})
      end
    end
  end

  test "get_skill_bundle returns an assigned archive chunk", %{
    host: host,
    socket: socket,
    tmp_dir: tmp_dir
  } do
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
    assert {:ok, _assignment} = Assignments.assign_skill(host, skill, %{"targets" => ["agents"]})
    assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    ref =
      push(socket, "get_skill_bundle", %{
        "slug" => "repo-review",
        "chunk_index" => 0,
        "chunk_size" => 8
      })

    assert_reply(ref, :ok, %{"ok" => true, "result" => chunk})
    assert chunk["slug"] == "repo-review"
    assert chunk["chunk_index"] == 0
    assert chunk["chunk_count"] > 1
    assert chunk["chunk_size"] == 8
    assert chunk["encoding"] == "base64"
    assert Base.decode64!(chunk["data"]) == binary_part(File.read!(archive_path), 0, 8)
  end

  test "accepts bounded skill inventory from the connected host", %{host: host, socket: socket} do
    assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    inventory = %{
      "active_directory" => "/tmp/host-skills",
      "truncated" => false,
      "directories" => [
        %{
          "path" => "/tmp/host-skills",
          "status" => "available",
          "skills" => [
            %{
              "name" => "local-skill",
              "managed" => false,
              "disable_model_invocation" => true,
              "ignored" => true
            }
          ]
        }
      ]
    }

    ref = push(socket, "skill_inventory", inventory)
    assert_reply(ref, :ok, %{"ok" => true})

    assert {:ok, %{skill_inventory: %{"directories" => [%{"skills" => [row]}]}}} =
             AgentManage.get_agent(host.id)

    assert row == %{
             "name" => "local-skill",
             "managed" => false,
             "disable_model_invocation" => true
           }

    [directory] = inventory["directories"]
    invalid = Map.put(directory, "skills", [%{row | "disable_model_invocation" => "true"}])
    ref = push(socket, "skill_inventory", %{inventory | "directories" => [invalid]})
    assert_reply(ref, :error, %{"reason" => "invalid_payload"})

    assert {:ok, %{skill_inventory: %{"active_directories" => ["/tmp/host-skills"]}}} =
             AgentManage.get_agent(host.id)

    ref = push(socket, "skill_inventory", Map.put(inventory, "active_directories", []))
    assert_reply(ref, :ok, %{"ok" => true})

    assert {:ok, %{skill_inventory: %{"active_directories" => [], "active_directory" => nil}}} =
             AgentManage.get_agent(host.id)

    ref = push(socket, "skill_inventory", Map.put(inventory, "active_directories", ["relative"]))
    assert_reply(ref, :error, %{"reason" => "invalid_payload"})

    ref = push(socket, "skill_inventory", %{inventory | "directories" => [%{"path" => "/tmp"}]})
    assert_reply(ref, :error, %{"reason" => "invalid_payload"})
  end

  test "sync_result replies ok and persists reported skill status", %{host: host, socket: socket} do
    assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    ref =
      push(socket, "sync_result", %{
        "results" => [
          %{
            "skill_name" => "agent-tools",
            "skill_slug" => "agent-tools",
            "checksum" => "sha256:abc",
            "targets" => ["agents"],
            "status" => "installed"
          }
        ]
      })

    assert_reply(ref, :ok, %{"ok" => true})

    persisted = Repo.get_by!(HostStatus, host_id: host.id, skill_name: "agent-tools")
    assert persisted.status == "installed"
    assert persisted.skill_slug == "agent-tools"
    assert persisted.desired_checksum == "sha256:abc"
    assert persisted.installed_checksum == "sha256:abc"
    assert persisted.targets == ["agents"]
  end

  test "sync_result rejects malformed payloads", %{host: host, socket: socket} do
    assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    ref = push(socket, "sync_result", "not-a-map")
    assert_reply(ref, :error, %{"reason" => "invalid_payload"})
  end

  test "sync_result rejects invalid optional field shapes", %{host: host, socket: socket} do
    assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

    ref =
      push(socket, "sync_result", %{
        "results" => [
          %{"skill_name" => "agent-tools", "targets" => "not-a-list", "status" => "failed"}
        ]
      })

    assert_reply(ref, :error, %{"reason" => "invalid_payload"})
  end

  test "round trips a config edit through the real authenticated host channel", %{
    host: host,
    token: token,
    tmp_dir: dir
  } do
    alias Backplane.HostAgent.{Channel, Config, Connector}

    endpoint =
      start_supervised!(
        {Gaoxy.HTTP, plug: {Backplane.Api.Endpoint, []}, ip: {127, 0, 0, 1}, port: 0}
      )

    %{local: {:ok, {_, port}}} = Gaoxy.info(endpoint, :http)
    path = Path.join(dir, "host_agent.toml")

    File.write!(path, """
    [agent]
    host_id = "#{host.id}"
    hub_url = "http://127.0.0.1:#{port}"
    token = "#{token}"
    machine_name = "original-machine"
    work_dir = "#{dir}"
    manifest_path = "#{dir}/manifest.json"
    """)

    unless Process.whereis(Backplane.HostAgent.ApiForwarderSupervisor) do
      start_supervised!(
        {DynamicSupervisor,
         name: Backplane.HostAgent.ApiForwarderSupervisor, strategy: :one_for_one}
      )
    end

    {:ok, config} = Config.load(path)
    assert {:ok, %{socket: client}} = Connector.connect(config)
    Process.unlink(client)
    on_exit(fn -> Channel.retire_socket(client) end)

    assert {:ok, %{"path" => ^path, "format" => "toml"} = initial} =
             AgentManage.read_config_file(host.id)

    refute initial["content"] =~ token
    assert initial["content"] =~ "original-machine"
    edit = String.replace(initial["content"], "original-machine", "updated-machine")
    assert {:ok, saved} = AgentManage.write_config_file(host.id, initial["revision"], edit)
    assert {:ok, ^saved} = AgentManage.read_config_file(host.id)
    assert {:ok, reloaded} = Config.load(path)
    assert reloaded.machine_name == "updated-machine"
    assert reloaded.token == token
    assert {:error, :conflict} = AgentManage.write_config_file(host.id, initial["revision"], edit)
  end

  test "config file requests and replies recheck token assignment", %{
    host: host,
    auth_token: token,
    socket: socket
  } do
    {:ok, _, socket} =
      subscribe_and_join(socket, "host_agent:#{host.id}", %{
        "config_file" => %{"protocol" => "config_file.v1"}
      })

    read = Task.async(fn -> AgentManage.read_config_file(host.id) end)
    assert_push("config_file_request", %{"operation" => "read", "call_id" => call_id})

    Repo.delete_all(
      from t in Backplane.Skills.HostAgentToken,
        where: t.host_id == ^host.id and t.auth_token_id == ^token.id
    )

    ref =
      push(socket, "config_file_result", %{
        "call_id" => call_id,
        "ok" => false,
        "error" => "conflict"
      })

    assert_reply(ref, :error, %{"reason" => "unauthorized"})
    assert {:error, :unauthorized} = Task.await(read)
    assert {:error, :unauthorized} = AgentManage.read_config_file(host.id)
    refute_push("config_file_request", _)
  end

  test "a connected agent can return the outcome of a cloud sync before any inventory", %{
    host: host,
    socket: socket
  } do
    {:ok, _, socket} =
      subscribe_and_join(socket, "host_agent:#{host.id}", %{"skill_controls" => true})

    task =
      Task.async(fn -> AgentManage.skill_action_request(host.id, %{"operation" => "sync"}) end)

    assert_push("skill_action_request", %{"operation" => "sync", "call_id" => id})

    result = %{
      "installed" => 2,
      "updated" => 0,
      "removed" => 0,
      "unchanged" => 1,
      "conflicts" => 1,
      "failed" => 0
    }

    ref =
      push(socket, "skill_action_result", %{"call_id" => id, "ok" => true, "result" => result})

    assert_reply(ref, :ok, %{"ok" => true})
    assert {:ok, ^result} = Task.await(task)
  end

  test "installed skill requests require a reported row and recheck the token before deletion", %{
    host: host,
    auth_token: token,
    socket: socket
  } do
    {:ok, _, socket} =
      subscribe_and_join(socket, "host_agent:#{host.id}", %{"skill_actions" => true})

    request = %{"operation" => "delete", "path" => "/skills", "name" => "local"}
    assert {:error, :not_reported} = AgentManage.skill_action_request(host.id, request)

    directory = %{
      "path" => "/skills",
      "status" => "available",
      "skills" => [%{"name" => "local", "managed" => false}]
    }

    ref = push(socket, "skill_inventory", %{"directories" => [directory], "truncated" => false})
    assert_reply(ref, :ok, %{"ok" => true})

    task = Task.async(fn -> AgentManage.skill_action_request(host.id, request) end)
    assert_push("skill_action_request", %{"operation" => "delete", "call_id" => id})

    Repo.delete_all(
      from a in Backplane.Skills.HostAgentToken,
        where: a.host_id == ^host.id and a.auth_token_id == ^token.id
    )

    ref = push(socket, "skill_action_result", %{"call_id" => id, "ok" => true, "result" => %{}})
    assert_reply(ref, :error, %{"reason" => "unauthorized"})
    assert {:error, :unauthorized} = Task.await(task)

    assert {:ok, %{skill_inventory: %{"directories" => [^directory]}}} =
             AgentManage.get_agent(host.id)

    assert {:error, :unauthorized} = AgentManage.skill_action_request(host.id, request)
    refute_push("skill_action_request", _)
  end

  test "plugin_call_result completes an admin-initiated host-agent plugin call", %{
    host: host,
    socket: socket
  } do
    assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})
    assert {:ok, entry} = AgentManage.get_agent(host.id)

    task =
      Task.async(fn ->
        AgentPlugins.install(entry, %{
          "plugin" => "memory",
          "runtime" => "hermes",
          "force" => "true"
        })
      end)

    assert_push("plugin_call", %{
      "call_id" => call_id,
      "name" => "host_agent::install_plugin",
      "arguments" => %{"plugin" => "memory", "runtime" => "hermes", "force" => true}
    })

    status = %{"plugin" => "memory", "runtime" => "hermes", "installed" => true}

    ref =
      push(socket, "plugin_call_result", %{
        "call_id" => call_id,
        "ok" => true,
        "result" => status
      })

    assert_reply(ref, :ok, %{"ok" => true})
    assert {:ok, ^status} = Task.await(task)
  end

  defmodule StubMcpTool do
    def call(args), do: {:ok, %{"echo" => args}}
  end

  describe "hub MCP proxy events" do
    setup %{host: host, socket: socket} do
      previous_tools = :ets.tab2list(:backplane_tools)

      on_exit(fn ->
        :ets.delete_all_objects(:backplane_tools)
        :ets.insert(:backplane_tools, previous_tools)
      end)

      :ok =
        ToolRegistry.register_managed("test", [
          %{
            name: "test::host_agent_channel_echo",
            description: "Echo test tool",
            input_schema: %{
              "type" => "object",
              "properties" => %{"value" => %{"type" => "string"}}
            },
            handler: &StubMcpTool.call/1
          }
        ])

      memory_tools =
        for name <- ["memory::search", "memory::remember"] do
          %{
            name: name,
            description: "Host Memory scope test tool",
            input_schema: %{"type" => "object"},
            handler: &StubMcpTool.call/1
          }
        end

      :ok = ToolRegistry.register_managed("memory", memory_tools)

      assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

      %{socket: socket}
    end

    test "mcp_tools_list hides tools outside the host Memory scope", %{socket: socket} do
      ref = push(socket, "mcp_tools_list", %{})

      assert_reply(ref, :ok, %{"ok" => true, "result" => %{"tools" => tools}})

      refute Enum.any?(tools, &(&1["name"] == "test::host_agent_channel_echo"))
    end

    test "global proxy access applies to every host except those with a saved opt-out", %{
      host: host,
      socket: socket
    } do
      key = HostAgentProxy.setting_key()
      cached = :ets.lookup(:backplane_settings, key)

      on_exit(fn ->
        :ets.delete(:backplane_settings, key)
        :ets.insert(:backplane_settings, cached)
      end)

      assert {:error, :invalid_mcp_selection} =
               HostAgentProxy.set_enabled(["managed:memory"], true)

      assert :ok = HostAgentProxy.set_enabled(["managed:test"], true)

      {other, _auth, other_token} = create_agent_with_token!("second-proxied-host")

      assert {:ok, other_socket} =
               connect(HostAgentSocket, %{"host_id" => other.id},
                 connect_info: %{x_headers: [{"x-backplane-host-token", other_token}]}
               )

      assert {:ok, _, other_socket} =
               subscribe_and_join(other_socket, "host_agent:#{other.id}", %{})

      ref = push(socket, "mcp_tools_list", %{})
      assert_reply(ref, :ok, %{"ok" => true, "result" => %{"tools" => tools}})
      assert Enum.any?(tools, &(&1["name"] == "test::host_agent_channel_echo"))

      request = %{"name" => "test::host_agent_channel_echo", "arguments" => %{"value" => "echo"}}
      ref = push(socket, "mcp_tool_call", request)

      assert_reply(ref, :ok, %{
        "ok" => true,
        "mcp_result" => true,
        "result" => %{"content" => [%{"text" => text}]}
      })

      assert Formata.JSON.decode!(text) == %{"echo" => %{"value" => "echo"}}

      ref = push(socket, "mcp_tool_call", %{request | "arguments" => %{"value" => 42}})
      assert_reply(ref, :ok, %{"ok" => false})

      assert {:ok, _} = HostAgentProxy.set_disabled_for_host(host, ["managed:test"])
      ref = push(socket, "mcp_tools_list", %{})
      assert_reply(ref, :ok, %{"ok" => true, "result" => %{"tools" => remaining}})
      refute Enum.any?(remaining, &(&1["name"] == request["name"]))

      ref = push(socket, "mcp_tool_call", request)
      assert_reply(ref, :ok, %{"ok" => false, "error" => "unauthorized"})

      ref = push(other_socket, "mcp_tool_call", request)
      assert_reply(ref, :ok, %{"ok" => true, "mcp_result" => true})

      assert :ok = HostAgentProxy.set_enabled(["managed:test"], false)
      ref = push(other_socket, "mcp_tool_call", request)
      assert_reply(ref, :ok, %{"ok" => false, "error" => "unauthorized"})

      assert :ok = HostAgentProxy.set_enabled(["managed:test"], true)
      ref = push(socket, "mcp_tool_call", request)
      assert_reply(ref, :ok, %{"ok" => false, "error" => "unauthorized"})
    end

    test "mcp_tools_list exposes only the independently granted host Memory surfaces", %{
      socket: socket
    } do
      Application.put_env(:backplane_api, :host_agent_scopes, ["host_agent.recall"])
      on_exit(fn -> Application.delete_env(:backplane_api, :host_agent_scopes) end)

      ref = push(socket, "mcp_tools_list", %{})
      assert_reply(ref, :ok, %{"ok" => true, "result" => %{"tools" => recall_tools}})
      recall_names = MapSet.new(recall_tools, & &1["name"])
      assert MapSet.member?(recall_names, "memory::search")
      refute MapSet.member?(recall_names, "memory::remember")

      Application.put_env(:backplane_api, :host_agent_scopes, ["host_agent.import"])

      ref = push(socket, "mcp_tools_list", %{})
      assert_reply(ref, :ok, %{"ok" => true, "result" => %{"tools" => import_tools}})
      import_names = MapSet.new(import_tools, & &1["name"])
      assert MapSet.member?(import_names, "memory::remember")
      refute MapSet.member?(import_names, "memory::search")

      Application.put_env(:backplane_api, :host_agent_scopes, ["host_agent.capture"])

      ref = push(socket, "mcp_tools_list", %{})
      assert_reply(ref, :ok, %{"ok" => true, "result" => %{"tools" => []}})
    end

    test "mcp_tool_call rejects tools outside the host Memory scope", %{socket: socket} do
      ref =
        push(socket, "mcp_tool_call", %{
          "name" => "test::host_agent_channel_echo",
          "arguments" => %{"value" => "ok"}
        })

      assert_reply(ref, :ok, %{"ok" => false, "error" => "unauthorized"})
    end

    test "mcp_tool_call returns invalid_payload for malformed payloads", %{socket: socket} do
      ref = push(socket, "mcp_tool_call", %{"name" => "test::host_agent_channel_echo"})
      assert_reply(ref, :error, %{"reason" => "invalid_payload"})
    end

    test "mcp_tool_call memory::remember stamps channel host", %{host: host, socket: socket} do
      ToolRegistry.deregister_managed("memory")
      :ok = ToolRegistry.register_managed("memory", Backplane.Memory.Tools.tools())

      ref =
        push(socket, "mcp_tool_call", %{
          "name" => "memory::remember",
          "arguments" => %{"content" => "channel host stamp", "host" => "spoofed-host"}
        })

      assert_reply(ref, :ok, %{"ok" => true})

      assert [record] =
               Repo.all(
                 from(r in Backplane.Memory.Record, where: r.content == "channel host stamp")
               )

      assert record.host_id == host.id
    end
  end

  defmodule StubHostEventIngest do
    def ingest_batch(auth_context, payload) do
      owner = :persistent_term.get({__MODULE__, :owner})
      send(owner, {:host_event_ingest, auth_context, payload})

      case :persistent_term.get({__MODULE__, :reply}) do
        {:raise, message} -> raise message
        {:exit, reason} -> exit(reason)
        reply -> reply
      end
    end
  end

  describe "host memory event ingest" do
    setup %{host: host, socket: socket} do
      :persistent_term.put({StubHostEventIngest, :owner}, self())

      Application.put_env(
        :backplane_api,
        :host_event_ingest_adapter,
        StubHostEventIngest
      )

      on_exit(fn ->
        Application.delete_env(:backplane_api, :host_event_ingest_adapter)
        _ = :persistent_term.erase({StubHostEventIngest, :owner})
        _ = :persistent_term.erase({StubHostEventIngest, :reply})
      end)

      assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})
      %{socket: socket}
    end

    test "memory_events returns the exact mixed acknowledgement and trusted auth context", %{
      host: host,
      auth_token: auth_token,
      socket: socket
    } do
      payload = %{
        "protocol" => "host_events.v1",
        "batch_id" => "batch_1",
        "host_id" => host.id,
        "events" => [%{"event_id" => "event_1"}, %{"event_id" => "event_2"}]
      }

      reply = %{
        "batch_id" => "batch_1",
        "results" => [
          %{
            "event_id" => "event_1",
            "status" => "accepted",
            "server_event_id" => "server_1"
          },
          %{
            "event_id" => "event_2",
            "status" => "rejected",
            "retryable" => false,
            "reason" => "host_mismatch"
          }
        ]
      }

      :persistent_term.put({StubHostEventIngest, :reply}, {:ok, reply})

      ref = push(socket, "memory_events", payload)
      assert_reply(ref, :ok, ^reply)

      assert_received {:host_event_ingest, auth_context, ^payload}

      assert %{host_id: host_id, auth_token_id: auth_token_id, scopes: scopes} = auth_context
      assert host_id == host.id
      assert auth_token_id == auth_token.id
      assert "host_agent.capture" in scopes
    end

    test "memory_events fails closed when the durable host registration disappears", %{
      host: host,
      socket: socket
    } do
      assert {:ok, _deleted_host} = Repo.delete(host)

      ref =
        push(socket, "memory_events", %{
          "protocol" => "host_events.v1",
          "batch_id" => "batch-missing-host",
          "host_id" => host.id,
          "events" => []
        })

      assert_reply(ref, :error, %{"code" => "unauthorized", "retryable" => false})
      refute_received {:host_event_ingest, _, _}
    end

    test "memory_events requires capture independently from recall and import", %{
      host: host,
      socket: socket
    } do
      Application.put_env(:backplane_api, :host_agent_scopes, [
        "host_agent.recall",
        "host_agent.import"
      ])

      on_exit(fn -> Application.delete_env(:backplane_api, :host_agent_scopes) end)

      ref =
        push(socket, "memory_events", %{
          "protocol" => "host_events.v1",
          "batch_id" => "capture-denied",
          "host_id" => host.id,
          "events" => []
        })

      assert_reply(ref, :error, %{"reason" => "unauthorized"})
      refute_received {:host_event_ingest, _, _}
    end

    test "memory_events rejects a spoofed batch host before calling the adapter", %{
      socket: socket
    } do
      :persistent_term.put({StubHostEventIngest, :reply}, {:ok, %{}})

      ref =
        push(socket, "memory_events", %{
          "protocol" => "host_events.v1",
          "batch_id" => "batch_1",
          "host_id" => Ecto.UUID.generate(),
          "events" => []
        })

      assert_reply(ref, :error, %{"reason" => "host_mismatch"})
      refute_received {:host_event_ingest, _, _}
    end

    test "memory_events rejects malformed protocol and fields", %{host: host, socket: socket} do
      malformed = [
        %{
          "protocol" => "host_events.v0",
          "batch_id" => "batch_1",
          "host_id" => host.id,
          "events" => []
        },
        %{"protocol" => "host_events.v1", "batch_id" => "", "host_id" => host.id, "events" => []},
        %{
          "protocol" => "host_events.v1",
          "batch_id" => "batch_1",
          "host_id" => "",
          "events" => []
        },
        %{
          "protocol" => "host_events.v1",
          "batch_id" => "batch_1",
          "host_id" => host.id,
          "events" => %{}
        },
        %{
          "protocol" => "host_events.v1",
          "batch_id" => "batch_1",
          "host_id" => host.id,
          "events" => [%{"payload" => self()}]
        },
        %{
          "protocol" => "host_events.v1",
          "batch_id" => <<255>>,
          "host_id" => host.id,
          "events" => []
        },
        "not-a-map"
      ]

      for payload <- malformed do
        ref = push(socket, "memory_events", payload)
        assert_reply(ref, :error, %{"reason" => "invalid_payload"})
      end

      refute_received {:host_event_ingest, _, _}
    end

    test "memory_events rejects batches over 100 events", %{host: host, socket: socket} do
      ref =
        push(socket, "memory_events", %{
          "protocol" => "host_events.v1",
          "batch_id" => "batch_1",
          "host_id" => host.id,
          "events" => Enum.map(1..101, &%{"event_id" => "event_#{&1}"})
        })

      assert_reply(ref, :error, %{"reason" => "batch_too_large"})
      refute_received {:host_event_ingest, _, _}
    end

    test "memory_events rejects encoded payloads over 512 KiB", %{host: host, socket: socket} do
      ref =
        push(socket, "memory_events", %{
          "protocol" => "host_events.v1",
          "batch_id" => "batch_1",
          "host_id" => host.id,
          "events" => [%{"event_id" => "event_1", "payload" => String.duplicate("x", 524_288)}]
        })

      assert_reply(ref, :error, %{"reason" => "payload_too_large"})
      refute_received {:host_event_ingest, _, _}
    end

    test "memory_events maps known domain errors to channel errors", %{
      host: host,
      socket: socket
    } do
      for {domain_reason, channel_reason} <- [
            {:invalid_batch, "invalid_payload"},
            {:host_mismatch, "host_mismatch"}
          ] do
        :persistent_term.put({StubHostEventIngest, :reply}, {:error, domain_reason})

        ref =
          push(socket, "memory_events", %{
            "protocol" => "host_events.v1",
            "batch_id" => "batch_1",
            "host_id" => host.id,
            "events" => []
          })

        assert_reply(ref, :error, %{"reason" => ^channel_reason})
      end
    end

    test "memory_events contains unexpected adapter errors", %{host: host, socket: socket} do
      assert_ingest_unavailable(socket, host, {:error, :database_went_away})
    end

    test "memory_events contains malformed adapter replies", %{host: host, socket: socket} do
      secret_marker = "must-not-appear-in-ingest-log"

      log =
        capture_log(fn ->
          assert_ingest_unavailable(socket, host, {:ok, %{"secret" => secret_marker}})
        end)

      refute log =~ secret_marker

      for reply <- [
            {:ok, %{}},
            {:ok, %{"batch_id" => "batch_1", "results" => [%{} | :improper]}},
            {:ok, %{"batch_id" => "batch_1", "results" => [self()]}},
            :not_an_ingest_reply
          ] do
        assert_ingest_unavailable(socket, host, reply)
      end
    end

    test "memory_events contains adapter exceptions", %{host: host, socket: socket} do
      assert_ingest_unavailable(socket, host, {:raise, "adapter exploded"})
    end

    test "memory_events contains adapter exits", %{host: host, socket: socket} do
      assert_ingest_unavailable(socket, host, {:exit, :adapter_stopped})
    end
  end

  test "history needs its own grant, uses socket identity and stays outside memory", %{
    host: host,
    socket: socket
  } do
    assert {:ok, _, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})
    ref = push(socket, "shell_history_hello", %{"account" => "dev"})
    assert_reply(ref, :error, %{"code" => "forbidden"})

    {:ok, _} =
      Backplane.Memory.ShellHistory.grant(%{
        group_id: "one",
        host_id: host.id,
        account: "dev",
        permissions: [:push, :pull],
        expires_at: DateTime.add(DateTime.utc_now(), 60)
      })

    ref = push(socket, "shell_history_hello", %{"account" => "dev"})
    assert_reply(ref, :ok, %{"group_id" => "one", "generation" => generation})
    base = %{"account" => "dev", "group_id" => "one", "generation" => generation}
    ref = push(socket, "shell_history_pull", Map.put(base, "host_id", "spoofed"))
    assert_reply(ref, :error, %{"code" => "forbidden"})

    event = %{
      "event_id" => Ecto.UUID.generate(),
      "seq" => 1,
      "revision" => 2,
      "shell" => "zsh",
      "source" => "live",
      "session_id" => "term",
      "occurred_at" => 100,
      "exit_code" => 0,
      "command" => "mix test"
    }

    ref = push(socket, "shell_history_push", Map.put(base, "events", [event]))
    assert_reply(ref, :ok, %{"results" => [%{"status" => "accepted"}]}, 2_000)
    ref = push(socket, "shell_history_pull", base)
    id = host.id
    assert_reply(ref, :ok, %{"events" => [%{"host_id" => ^id, "command" => "mix test"}]})
    refute Repo.exists?(from(e in MemoryEvent, where: e.host_id == ^id))
    assert [] = Backplane.Memory.Records.list(%{"host_id" => id})
    assert :ok = Backplane.Memory.ShellHistory.revoke(id, "dev")
    ref = push(socket, "shell_history_pull", base)
    assert_reply(ref, :error, %{"code" => "forbidden"})
  end

  describe "memory_pull" do
    setup %{host: host, socket: socket} do
      assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})
      %{socket: socket}
    end

    test "memory_pull returns socket host records and a cursor", %{host: host, socket: socket} do
      {:ok, mine} =
        Backplane.Memory.Records.remember(%{
          "content" => "mine",
          "writer" => "agent",
          "host_id" => host.id,
          "observed_at" => "2026-12-11T00:00:00Z",
          "request_key" => "host-agent:pull-key"
        })

      {:ok, _other} =
        Backplane.Memory.Records.remember(%{
          "content" => "other",
          "writer" => "agent",
          "host_id" => "someone-else"
        })

      ref =
        push(socket, "memory_pull", %{"cursor" => nil, "limit" => 10, "host_id" => "someone-else"})

      assert_reply(ref, :ok, %{"records" => [rec], "cursor" => cursor})
      assert rec["id"] == mine.id
      assert rec["content"] == "mine"
      assert rec["request_key"] == "host-agent:pull-key"
      assert {:ok, observed_at, 0} = DateTime.from_iso8601(rec["observed_at"])
      assert DateTime.compare(observed_at, ~U[2026-12-11 00:00:00Z]) == :eq
      assert is_binary(rec["updated_at"])
      assert cursor == %{"updated_at" => rec["updated_at"], "id" => mine.id}

      ref = push(socket, "memory_pull", %{"cursor" => cursor, "limit" => 10})
      assert_reply(ref, :ok, %{"records" => [], "cursor" => ^cursor})
    end

    test "memory_pull without recall scope is unauthorized", %{socket: socket} do
      Application.put_env(:backplane_api, :host_agent_scopes, ["host_agent.capture"])
      on_exit(fn -> Application.delete_env(:backplane_api, :host_agent_scopes) end)

      ref = push(socket, "memory_pull", %{"cursor" => nil, "limit" => 10})
      assert_reply(ref, :error, %{"code" => "unauthorized"})
    end

    test "v2 pull replays legacy rows for its socket host and returns a stable cursor", %{
      host: host,
      socket: socket
    } do
      {:ok, mine} =
        Backplane.Memory.Records.remember(%{
          "content" => "legacy mirror gap",
          "writer" => "agent",
          "host_id" => host.id,
          "request_key" => "legacy-gap"
        })

      {:ok, other} =
        Backplane.Memory.Records.remember(%{
          "content" => "other host",
          "writer" => "agent",
          "host_id" => "someone-else"
        })

      # Migration marks legacy rows with zero. The surrounding test sandbox is
      # uncommitted, so actual commit ordering is covered by SyncConcurrencyTest.
      Repo.update_all(
        from(r in Backplane.Memory.Record, where: r.id in ^[mine.id, other.id]),
        set: [sync_xid: 0]
      )

      old_cursor = %{"updated_at" => DateTime.to_iso8601(mine.updated_at), "id" => mine.id}

      ref =
        push(socket, "memory_pull", %{
          "protocol" => "memory_records.v2",
          "cursor" => old_cursor,
          "host_id" => "someone-else"
        })

      assert_reply(ref, :ok, %{"records" => [record], "cursor" => cursor})
      assert record["id"] == mine.id
      assert record["request_key"] == "legacy-gap"
      refute Map.has_key?(record, "sync_xid")
      assert cursor == %{"version" => 2, "xid" => 0, "id" => mine.id}

      ref = push(socket, "memory_pull", %{"protocol" => "memory_records.v2", "cursor" => cursor})
      assert_reply(ref, :ok, %{"records" => [], "cursor" => ^cursor})
    end

    test "v2 pull rejects malformed transaction cursors", %{socket: socket} do
      for bad <- [
            %{"version" => 2, "xid" => -1, "id" => Ecto.UUID.generate()},
            %{"version" => 2, "xid" => "10", "id" => Ecto.UUID.generate()},
            %{"version" => 2, "xid" => 0, "id" => "invalid"},
            %{"version" => 3, "xid" => 0, "id" => Ecto.UUID.generate()}
          ] do
        ref = push(socket, "memory_pull", %{"protocol" => "memory_records.v2", "cursor" => bad})
        assert_reply(ref, :error, %{"code" => "invalid_cursor"})
      end
    end

    test "v2 pull reports imported future transaction history without resetting it", %{
      host: host,
      socket: socket
    } do
      {:ok, record} =
        Backplane.Memory.Records.remember(%{
          "content" => "restored record",
          "writer" => "user",
          "host_id" => host.id
        })

      future = 9_223_372_036_854_775_806

      Repo.update_all(
        from(r in Backplane.Memory.Record, where: r.id == ^record.id),
        set: [sync_xid: future]
      )

      ref = push(socket, "memory_pull", %{"protocol" => "memory_records.v2", "cursor" => nil})
      assert_reply(ref, :error, %{"code" => "sync_history_requires_rebase", "retryable" => false})
      assert Repo.get!(Backplane.Memory.Record, record.id).sync_xid == future
    end

    test "memory_pull with malformed cursor returns invalid_cursor", %{socket: socket} do
      for bad <- [%{"updated_at" => "nope", "id" => "x"}, %{"id" => Ecto.UUID.generate()}, "str"] do
        ref = push(socket, "memory_pull", %{"cursor" => bad, "limit" => 10})
        assert_reply(ref, :error, %{"code" => "invalid_cursor"})
      end
    end
  end

  describe "host trace sync" do
    test "trace_sync persists items and returns per-item ok acks", %{host: host, socket: socket} do
      assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

      ref =
        push(socket, "trace_sync", %{
          "protocol" => "host_trace.v1",
          "items" => [valid_trace_item(1)]
        })

      assert_reply(ref, :ok, %{
        "ok" => true,
        "result" => %{"items" => [%{"seq" => 1, "status" => "ok"}]}
      })

      event = Repo.get_by!(Event, host_id: host.id, agent_seq: 1)
      assert event.trace_id == "0123456789abcdef0123456789abcdef"
      assert event.span_id == "0123456789abcdef"
      assert event.event == "agent.started"
    end

    test "trace_sync returns mixed ok and error item acks", %{host: host, socket: socket} do
      assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

      ref =
        push(socket, "trace_sync", %{
          "protocol" => "host_trace.v1",
          "items" => [
            valid_trace_item(1),
            valid_trace_item(2, %{"span_id" => "bad"})
          ]
        })

      assert_reply(ref, :ok, %{
        "ok" => true,
        "result" => %{
          "items" => [
            %{"seq" => 1, "status" => "ok"},
            %{"seq" => 2, "status" => "error", "error" => error}
          ]
        }
      })

      assert error =~ "span_id"
      assert Repo.get_by!(Event, host_id: host.id, agent_seq: 1)
      refute Repo.get_by(Event, host_id: host.id, agent_seq: 2)
    end

    test "trace_sync rejects malformed payloads", %{host: host, socket: socket} do
      assert {:ok, _reply, socket} = subscribe_and_join(socket, "host_agent:#{host.id}", %{})

      ref = push(socket, "trace_sync", %{"protocol" => "host_trace.v1", "items" => "bad"})
      assert_reply(ref, :error, %{"reason" => "invalid_payload"})
    end
  end

  defp create_agent_with_token!(name) do
    assert {:ok, host, auth_token, token} = Hosts.create_agent_with_token(%{"name" => name})
    {host, auth_token, token}
  end

  defp push_memory_events(socket, host, batch_id, event) do
    push(socket, "memory_events", %{
      "protocol" => "host_events.v1",
      "batch_id" => batch_id,
      "host_id" => host.id,
      "events" => [event]
    })
  end

  defp captured_memory_event(host, sequence) do
    payload = %{"message" => "capture #{sequence}"}

    %{
      "event_id" => Ecto.UUID.generate(),
      "schema_version" => 1,
      "host_id" => host.id,
      "agent_id" => "channel-agent",
      "client_id" => "caller-controlled-client",
      "integration" => "codex",
      "project" => "/workspace/backplane",
      "session_id" => "rotation-session",
      "parent_session_id" => nil,
      "sequence" => sequence,
      "event_type" => "agent.prompt.submitted",
      "occurred_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "captured_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "idempotency_key" => "rotation-session:#{sequence}",
      "payload_hash" => EventValidator.payload_hash(payload),
      "privacy" => %{"filtered" => true, "filter_version" => "1"},
      "trace" => %{"correlation_id" => "rotation-#{sequence}"},
      "payload" => payload
    }
  end

  defp assert_ingest_unavailable(socket, host, adapter_reply) do
    :persistent_term.put({StubHostEventIngest, :reply}, adapter_reply)

    ref =
      push(socket, "memory_events", %{
        "protocol" => "host_events.v1",
        "batch_id" => "batch_1",
        "host_id" => host.id,
        "events" => []
      })

    assert_reply(ref, :error, %{"reason" => "ingest_unavailable"})

    heartbeat_ref = push(socket, "heartbeat", %{"agent_version" => "test"})
    assert_reply(heartbeat_ref, :ok, %{"ok" => true})
  end

  defp valid_trace_item(seq, overrides \\ %{}) do
    Map.merge(
      %{
        "seq" => seq,
        "trace_id" => "0123456789abcdef0123456789abcdef",
        "span_id" => "0123456789abcdef",
        "parent_id" => nil,
        "event" => "agent.started",
        "measurements" => %{"duration_ms" => 12.5},
        "metadata" => %{"tool" => "test"},
        "occurred_at" => "2026-07-06T10:15:30.123456Z"
      },
      overrides
    )
  end
end
