defmodule Backplane.HostAgent.SkillActionsTest do
  use ExUnit.Case, async: true

  alias Backplane.HostAgent.{AgentChannel, SkillActions}

  @moduletag :tmp_dir
  @call_id "df80ba65-7194-4272-a734-bbc2f6ad2aaf"
  @name "sample-skill"

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "skills")
    skill = Path.join(root, @name)
    File.mkdir_p!(skill)

    File.write!(
      Path.join(skill, "SKILL.md"),
      "---\nname: sample-skill\ndescription: Example\n---\nDo something.\n"
    )

    state = %{topic: "host_agent:local", hooks: %{}}
    {:ok, root: root, skill: skill, channel: state}
  end

  test "exports bounded chunks of the complete bundle without the agent ownership marker",
       %{root: root, skill: skill, channel: channel} do
    report = report([root])
    {:noreply, channel} = AgentChannel.handle_info({SkillActions, :report, report}, channel)
    asset = :crypto.strong_rand_bytes(200_000)
    File.mkdir!(Path.join(skill, "scripts"))
    File.write!(Path.join([skill, "scripts", "tool.bin"]), asset)
    File.write!(Path.join(skill, ".backplane-host-agent"), "private host owner")

    assert %{
             "ok" => true,
             "result" => %{"transfer_id" => token, "size" => size, "sha256" => sha256}
           } =
             request(channel, "export", row(root))

    assert size > 196_608
    assert %{"error" => "transfer_busy"} = request(channel, "export", row(root))

    assert %{"error" => "invalid_offset"} =
             request(channel, "export_chunk", %{"transfer_id" => token, "offset" => size})

    assert %{"result" => %{"data" => first, "offset" => 0}} =
             request(channel, "export_chunk", %{"transfer_id" => token, "offset" => 0})

    assert %{"result" => %{"data" => second, "offset" => 196_608}} =
             request(channel, "export_chunk", %{"transfer_id" => token, "offset" => 196_608})

    bytes = Base.decode64!(first) <> Base.decode64!(second)
    assert byte_size(bytes) == size
    assert Base.encode16(:crypto.hash(:sha256, bytes), case: :lower) == sha256
    assert {:ok, files} = :erl_tar.extract({:binary, bytes}, [:memory, :compressed])

    assert Map.new(files) == %{
             ~c"sample-skill/SKILL.md" => File.read!(Path.join(skill, "SKILL.md")),
             ~c"sample-skill/scripts/tool.bin" => asset
           }

    assert %{"result" => %{}} = request(channel, "export_close", %{"transfer_id" => token})

    assert %{"error" => "invalid_transfer"} =
             request(channel, "export_chunk", %{"transfer_id" => token, "offset" => 0})
  end

  test "deletion returns directory aliases and never follows nested symlinks",
       %{tmp_dir: tmp, root: root, skill: skill, channel: channel} do
    alias_root = Path.join(tmp, "alias")
    outside = Path.join(tmp, "private-file")
    File.ln_s!(root, alias_root)
    File.write!(outside, "outside")
    File.ln_s!(outside, Path.join(skill, "link"))

    {:noreply, channel} =
      AgentChannel.handle_info({SkillActions, :report, report([root, alias_root])}, channel)

    assert %{"ok" => true, "result" => %{"removed" => rows}} =
             request(channel, "delete", row(alias_root))

    assert Enum.sort(rows) == Enum.sort([row(root), row(alias_root)])
    assert File.read!(outside) == "outside"
    refute File.exists?(skill)
    assert File.ls!(root) == []
    assert %{"error" => "not_reported"} = request(channel, "delete", row(root))
  end

  test "outside directory links may be unlinked without reading or removing their target",
       %{tmp_dir: tmp, root: root, skill: skill, channel: channel} do
    outside = Path.join(tmp, "outside")
    File.rename!(skill, outside)
    File.ln_s!(outside, skill)

    {:noreply, channel} =
      AgentChannel.handle_info({SkillActions, :report, report([root])}, channel)

    assert %{"error" => "unsafe_path"} = request(channel, "export", row(root))
    assert %{"ok" => true} = request(channel, "delete", row(root))
    assert File.regular?(Path.join(outside, "SKILL.md"))
    assert {:error, :enoent} = File.lstat(skill)
  end

  test "exports a link to a skill also reported in another root", %{
    tmp_dir: tmp,
    root: root,
    skill: skill,
    channel: channel
  } do
    links = Path.join(tmp, "other-runtime")
    File.mkdir!(links)
    File.ln_s!(skill, Path.join(links, @name))

    {:noreply, channel} =
      AgentChannel.handle_info({SkillActions, :report, report([links, root])}, channel)

    assert %{"ok" => true, "result" => %{"transfer_id" => token}} =
             request(channel, "export", row(links))

    assert %{"ok" => true} = request(channel, "export_close", %{"transfer_id" => token})
    assert %{"ok" => true} = request(channel, "delete", row(links))
    assert File.regular?(Path.join(skill, "SKILL.md"))
  end

  test "rejects unreported paths, withdrawn entries and replaced directories",
       %{tmp_dir: tmp, root: root, skill: skill, channel: channel} do
    {:noreply, channel} =
      AgentChannel.handle_info({SkillActions, :report, report([root])}, channel)

    assert %{"error" => "not_reported"} = request(channel, "delete", row(tmp))

    assert %{"error" => "not_reported"} =
             request(channel, "delete", %{"path" => root, "name" => "../skills/sample-skill"})

    File.rename!(skill, Path.join(tmp, "original"))
    File.mkdir!(skill)
    File.write!(Path.join(skill, "SKILL.md"), "replacement")
    assert %{"error" => "stale_skill"} = request(channel, "delete", row(root))
    assert File.read!(Path.join(skill, "SKILL.md")) == "replacement"
    {:noreply, channel} = AgentChannel.handle_info({SkillActions, :report, report([])}, channel)
    assert %{"error" => "not_reported"} = request(channel, "export", row(root))
  end

  defp report(roots) do
    %{
      "directories" =>
        Enum.map(
          roots,
          &%{"path" => &1, "status" => "available", "skills" => [%{"name" => @name}]}
        )
    }
  end

  defp row(root), do: %{"path" => root, "name" => @name}

  defp request(channel, operation, fields) do
    request = Map.merge(fields, %{"call_id" => @call_id, "operation" => operation})

    assert {:noreply, _channel} =
             AgentChannel.handle_message("skill_action_request", request, channel)

    assert_receive {:"$gen_cast",
                    {:push, "skill_action_result", %{"call_id" => @call_id} = response, owner}},
                   3_000

    assert is_pid(owner)
    response
  end
end
