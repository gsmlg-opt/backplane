defmodule Backplane.Skills.HostSkillActionsTest do
  use BackplaneSkills.DataCase, async: false

  import Backplane.SkillArchiveCase

  alias Backplane.Skills
  alias Backplane.Skills.{AgentManage, Blob, HostSkillActions, Hosts}

  @moduletag :tmp_dir
  @blob_setting "skills.blob.local_root"
  @chunk_bytes 192 * 1024
  @revision String.duplicate("a", 64)

  setup %{tmp_dir: tmp_dir} do
    original = Backplane.Settings.get(@blob_setting)
    :ets.insert(:backplane_settings, {@blob_setting, Path.join(tmp_dir, "blobs")})
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "host-uploads"})

    :ok =
      AgentManage.register_connection(host, token, self(), %{
        skill_actions_supported: true,
        skill_controls_supported: true
      })

    on_exit(fn ->
      AgentManage.stop_agent(host.id)
      :ets.insert(:backplane_settings, {@blob_setting, original})
    end)

    {:ok, host: host}
  end

  test "uploads a multi-chunk archive with its assets and rejects a damaged transfer in the same batch",
       %{host: host, tmp_dir: tmp} do
    resource = :crypto.strong_rand_bytes(@chunk_bytes + 1024)
    good = %{"path" => "/skills", "name" => "host-example"}
    damaged = %{"path" => "/skills", "name" => "damaged"}
    report(host, [good, damaged])

    bytes =
      create_archive!(tmp, [
        {"host-example/SKILL.md", skill_md(name: "host-example")},
        {"host-example/references/data.bin", resource}
      ])
      |> File.read!()

    assert byte_size(bytes) > @chunk_bytes
    upload = Task.async(fn -> HostSkillActions.run(host.id, :upload, [good, damaged]) end)
    serve_export(host.id, good, bytes, Base.encode16(:crypto.hash(:sha256, bytes), case: :lower))
    serve_export(host.id, damaged, bytes, String.duplicate("0", 64))
    assert %{succeeded: [^good], failed: [{^damaged, :checksum_mismatch}]} = Task.await(upload)

    assert {:ok, %{skill_inventory: %{"directories" => [directory]}}} =
             AgentManage.get_agent(host.id)

    assert Map.new(directory["skills"], &{&1["name"], &1["managed"]}) == %{
             "host-example" => true,
             "damaged" => false
           }

    refute_received {:agent_push, "skill_action_request", %{"operation" => "export_commit"}}

    assert [%{slug: "host-example", archive_ref: ref, file_count: 2}] =
             Skills.list_all(source_kind: "archive")

    assert {:ok, stream} = Blob.get(ref)
    assert {:ok, files} = :erl_tar.extract({:binary, Enum.join(stream)}, [:memory, :compressed])
    assert {~c"host-example/references/data.bin", resource} in files
  end

  test "a rejected marker leaves the upload unsynced and releases the transfer", %{
    host: host,
    tmp_dir: tmp
  } do
    entry = %{"path" => "/skills", "name" => "retry-me"}
    report(host, [entry])

    bytes =
      create_archive!(tmp, [{"retry-me/SKILL.md", skill_md(name: "retry-me")}]) |> File.read!()

    upload = Task.async(fn -> HostSkillActions.run(host.id, :upload, [entry]) end)

    serve_export(
      host.id,
      entry,
      bytes,
      Base.encode16(:crypto.hash(:sha256, bytes), case: :lower),
      false
    )

    assert %{succeeded: [], failed: [{^entry, :adoption_failed}]} = Task.await(upload)

    assert {:ok, %{skill_inventory: %{"directories" => [directory]}}} =
             AgentManage.get_agent(host.id)

    assert [%{"managed" => false}] = directory["skills"]
  end

  test "deletes one physical entry once across reported aliases and keeps other failures separate",
       %{host: host} do
    first = %{"path" => "/skills", "name" => "shared"}
    alias_row = %{"path" => "/alias", "name" => "shared"}
    missing = %{"path" => "/elsewhere", "name" => "shared"}
    report(host, [first, alias_row])

    action =
      Task.async(fn -> HostSkillActions.run(host.id, :delete, [first, alias_row, missing]) end)

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "delete", "path" => "/skills", "call_id" => id}}

    reply(host.id, id, %{"removed" => [first, alias_row]})

    assert %{succeeded: [^first, ^alias_row], failed: [{^missing, :not_reported}]} =
             Task.await(action)

    refute_received {:agent_push, "skill_action_request", _}

    assert {:ok, %{skill_inventory: %{"directories" => directories}}} =
             AgentManage.get_agent(host.id)

    assert Enum.all?(directories, &(&1["skills"] == []))
  end

  test "reset previews all local and managed skills and sends only the confirmed revision",
       %{host: host} do
    entries = [%{"path" => "/a", "name" => "local"}, %{"path" => "/b", "name" => "managed"}]
    inventory = reset_inventory()

    preview = Task.async(fn -> HostSkillActions.prepare_reset(host.id) end)
    refresh(host, inventory)
    assert {:ok, %{entries: ^entries, revision: @revision} = confirmed} = Task.await(preview)

    reset = Task.async(fn -> HostSkillActions.reset(host.id, confirmed) end)
    refresh(host, inventory)

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "reset", "revision" => @revision, "call_id" => id} = request}

    refute Map.has_key?(request, "directories")
    assert {:error, :busy} = AgentManage.skill_action_request(host.id, %{"operation" => "sync"})

    counts = Map.new(~w(installed updated removed unchanged conflicts failed), &{&1, 0})
    reply(host.id, id, counts)
    assert {:ok, ^counts} = Task.await(reset)
  end

  test "a confirmed reset continues to sync when its caller closes", %{host: host} do
    [root | _] = reset_inventory()["directories"]
    entries = [%{"path" => "/b", "name" => "managed"}]
    confirmed = %{entries: entries, revision: @revision}
    caller = Task.async(fn -> HostSkillActions.reset(host.id, confirmed) end)

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "refresh", "call_id" => id}}

    Task.shutdown(caller, :brutal_kill)

    :ok =
      AgentManage.report_skill_inventory(
        host.id,
        %{reset_inventory() | "directories" => [root]},
        self()
      )

    reply(host.id, id, %{})

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "reset", "revision" => @revision, "call_id" => id}}

    reply(
      host.id,
      id,
      Map.new(~w(installed updated removed unchanged conflicts failed), &{&1, 0})
    )
  end

  test "an initialization and an individual deletion cannot run concurrently", %{host: host} do
    reset = %{"operation" => "reset", "revision" => @revision}
    delete = %{"operation" => "delete", "path" => "/a", "name" => "local"}

    for {first, second} <- [{reset, delete}, {delete, reset}] do
      :ok = AgentManage.report_skill_inventory(host.id, reset_inventory(), self())
      pending = Task.async(fn -> AgentManage.skill_action_request(host.id, first) end)
      assert_receive {:agent_push, "skill_action_request", %{"call_id" => id}}
      other = Task.async(fn -> AgentManage.skill_action_request(host.id, second) end)
      assert {:ok, {:error, :busy}} = Task.yield(other, 1000)
      refute_received {:agent_push, "skill_action_request", _}

      :ok = AgentManage.complete_skill_action(host.id, id, %{"ok" => false, "error" => "busy"})
      assert {:error, :busy} = Task.await(pending)
    end
  end

  test "reset refuses stale, truncated, unreadable, unconfigured and changed inventories", %{
    host: host
  } do
    good = reset_inventory()
    :ok = AgentManage.report_skill_inventory(host.id, good, self())
    [first | rest] = good["directories"]

    for {inventory, reason} <- [
          {nil, :incomplete_inventory},
          {%{good | "truncated" => true}, :incomplete_inventory},
          {%{good | "directories" => [%{first | "status" => "unavailable"} | rest]},
           :incomplete_inventory},
          {%{good | "active_directories" => []}, :no_deployment_directory},
          {Map.delete(good, "reset_revision"), :unsupported},
          {%{good | "reset_revision" => "invalid"}, :unsupported},
          {good, :inventory_changed}
        ] do
      reset = Task.async(fn -> HostSkillActions.reset(host.id, []) end)
      refresh(host, inventory)
      assert {:error, ^reason} = Task.await(reset)
      refute_received {:agent_push, "skill_action_request", _}
    end
  end

  test "same paths with a different filesystem identity invalidate confirmation", %{host: host} do
    preview = Task.async(fn -> HostSkillActions.prepare_reset(host.id) end)
    refresh(host, reset_inventory())
    assert {:ok, confirmed} = Task.await(preview)
    reset = Task.async(fn -> HostSkillActions.reset(host.id, confirmed) end)
    refresh(host, %{reset_inventory() | "reset_revision" => String.duplicate("b", 64)})
    assert {:error, :inventory_changed} = Task.await(reset)

    assert {:error, :not_reported} =
             AgentManage.skill_action_request(host.id, %{
               "operation" => "reset",
               "revision" => @revision
             })

    refute_received {:agent_push, "skill_action_request", _}
  end

  test "a failed host reset never triggers another sync", %{host: host} do
    [first | _] = reset_inventory()["directories"]
    entries = [%{"path" => "/b", "name" => "managed"}]

    reset =
      Task.async(fn ->
        HostSkillActions.reset(host.id, %{entries: entries, revision: @revision})
      end)

    refresh(host, %{reset_inventory() | "directories" => [first]})

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "reset", "call_id" => id}}

    :ok =
      AgentManage.complete_skill_action(host.id, id, %{"ok" => false, "error" => "delete_failed"})

    assert {:error, :delete_failed} = Task.await(reset)
    refute_received {:agent_push, "skill_action_request", _}
  end

  test "an empty configured root still runs sync and exposes a sync failure", %{host: host} do
    root = %{"path" => "/b", "status" => "missing", "skills" => []}

    reset =
      Task.async(fn -> HostSkillActions.reset(host.id, %{entries: [], revision: @revision}) end)

    refresh(host, %{reset_inventory() | "directories" => [root]})

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "reset", "call_id" => id}}

    :ok =
      AgentManage.complete_skill_action(host.id, id, %{"ok" => false, "error" => "sync_failed"})

    assert {:error, :sync_failed} = Task.await(reset)
    refute_received {:agent_push, "skill_action_request", _}
  end

  defp reset_inventory do
    %{
      "reset_revision" => @revision,
      "truncated" => false,
      "active_directories" => ["/b"],
      "directories" => [
        %{
          "path" => "/b",
          "status" => "available",
          "skills" => [%{"name" => "managed", "managed" => true}]
        },
        %{
          "path" => "/a",
          "status" => "available",
          "skills" => [%{"name" => "local", "managed" => false}]
        },
        %{"path" => "/missing", "status" => "missing", "skills" => []}
      ]
    }
  end

  defp refresh(host, inventory) do
    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "refresh", "call_id" => id}}

    if inventory, do: :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    reply(host.id, id, %{})
  end

  defp report(host, entries) do
    dirs =
      for {path, skills} <- Enum.group_by(entries, & &1["path"]) do
        %{
          "path" => path,
          "status" => "available",
          "skills" => Enum.map(skills, &%{"name" => &1["name"], "managed" => false})
        }
      end

    :ok =
      AgentManage.report_skill_inventory(
        host.id,
        %{"active_directories" => ["/skills"], "directories" => dirs, "truncated" => false},
        self()
      )
  end

  defp serve_export(host_id, %{"name" => name, "path" => path}, bytes, digest, accept \\ true) do
    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "export", "name" => ^name, "call_id" => call_id}},
                   1_000

    transfer = Ecto.UUID.generate()
    size = byte_size(bytes)
    reply(host_id, call_id, %{"transfer_id" => transfer, "size" => size, "sha256" => digest})

    for offset <- 0..(size - 1)//@chunk_bytes do
      assert_receive {:agent_push, "skill_action_request",
                      %{
                        "operation" => "export_chunk",
                        "transfer_id" => ^transfer,
                        "offset" => ^offset,
                        "call_id" => id
                      }},
                     1_000

      data = binary_part(bytes, offset, min(@chunk_bytes, size - offset)) |> Base.encode64()
      reply(host_id, id, %{"offset" => offset, "data" => data})
    end

    if digest == Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) do
      assert_receive {:agent_push, "skill_action_request",
                      %{
                        "operation" => "export_commit",
                        "transfer_id" => ^transfer,
                        "path" => ^path,
                        "name" => ^name,
                        "slug" => ^name,
                        "call_id" => commit
                      }},
                     3000

      if accept,
        do: reply(host_id, commit, %{"managed" => true}),
        else: reply(host_id, commit, %{})
    end

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "export_close", "transfer_id" => ^transfer, "call_id" => id}},
                   1_000

    reply(host_id, id, %{})
  end

  defp reply(host_id, id, result) do
    assert :ok =
             AgentManage.complete_skill_action(host_id, id, %{"ok" => true, "result" => result})
  end
end
