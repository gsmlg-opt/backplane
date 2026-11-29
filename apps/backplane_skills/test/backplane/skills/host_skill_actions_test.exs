defmodule Backplane.Skills.HostSkillActionsTest do
  use BackplaneSkills.DataCase, async: false

  import Backplane.SkillArchiveCase

  alias Backplane.Skills
  alias Backplane.Skills.{AgentManage, Blob, HostSkillActions, Hosts}

  @moduletag :tmp_dir
  @blob_setting "skills.blob.local_root"
  @chunk_bytes 192 * 1024

  setup %{tmp_dir: tmp_dir} do
    original = Backplane.Settings.get(@blob_setting)
    :ets.insert(:backplane_settings, {@blob_setting, Path.join(tmp_dir, "blobs")})
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "host-uploads"})
    :ok = AgentManage.register_connection(host, token, self(), %{skill_actions_supported: true})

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

    assert [%{slug: "host-example", archive_ref: ref, file_count: 2}] =
             Skills.list_all(source_kind: "archive")

    assert {:ok, stream} = Blob.get(ref)
    assert {:ok, files} = :erl_tar.extract({:binary, Enum.join(stream)}, [:memory, :compressed])
    assert {~c"host-example/references/data.bin", resource} in files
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
        %{"directories" => dirs, "truncated" => false},
        self()
      )
  end

  defp serve_export(host_id, %{"name" => name}, bytes, digest) do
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
