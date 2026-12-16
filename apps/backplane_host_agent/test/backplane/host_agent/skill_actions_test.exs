defmodule Backplane.HostAgent.SkillActionsTest do
  use ExUnit.Case, async: true

  alias Backplane.HostAgent.{AgentChannel, Installer, SkillActions, SkillInventory}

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

  test "commits an uploaded active skill and preserves its managed status on a fresh scan",
       %{root: root, skill: skill, channel: channel} do
    {_inventory, entries} = SkillActions.snapshot(reset_inventory([root]))
    {:noreply, channel} = AgentChannel.handle_info({SkillActions, :report, entries}, channel)

    assert %{"ok" => true, "result" => %{"transfer_id" => token}} =
             request(channel, "export", row(root))

    refute Installer.managed?(skill, "local")
    fields = Map.merge(row(root), %{"transfer_id" => token, "slug" => @name})

    assert %{"error" => "invalid_transfer"} =
             request(channel, "export_commit", %{fields | "transfer_id" => "wrong"})

    assert %{"ok" => true, "result" => %{"managed" => true}} =
             request(channel, "export_commit", Map.put(fields, "host_id", "untrusted"))

    assert File.read!(Path.join(skill, ".backplane-host-agent")) == "local"
    assert Installer.managed?(skill, "local")

    config = %{host_id: "local", targets: [%{name: "agents", enabled: true, path: root}]}
    inventory = SkillInventory.scan(config, config)
    directory = Enum.find(inventory["directories"], &(&1["path"] == root))
    assert [%{"name" => @name, "managed" => true}] = directory["skills"]
    assert %{"ok" => true} = request(channel, "export_close", %{"transfer_id" => token})
  end

  test "an asset modified after export cannot be marked as synced",
       %{root: root, skill: skill, channel: channel} do
    asset = Path.join(skill, "asset.txt")
    File.write!(asset, "original")
    {_inventory, entries} = SkillActions.snapshot(reset_inventory([root]))
    {:noreply, channel} = AgentChannel.handle_info({SkillActions, :report, entries}, channel)
    assert %{"result" => %{"transfer_id" => token}} = request(channel, "export", row(root))
    File.write!(asset, "modified")
    fields = Map.merge(row(root), %{"transfer_id" => token, "slug" => @name})
    assert %{"error" => "stale_skill"} = request(channel, "export_commit", fields)
    refute File.exists?(Path.join(skill, ".backplane-host-agent"))
    assert %{"ok" => true} = request(channel, "export_close", %{"transfer_id" => token})
  end

  test "inactive roots and a cloud slug different from the local name cannot be adopted",
       %{root: root, skill: skill, channel: channel} do
    for active <- [[], [root]] do
      {_inventory, entries} =
        SkillActions.snapshot(Map.put(reset_inventory([root]), "active_directories", active))

      {:noreply, channel} = AgentChannel.handle_info({SkillActions, :report, entries}, channel)
      assert %{"result" => %{"transfer_id" => token}} = request(channel, "export", row(root))
      slug = if active == [], do: @name, else: "another-skill"
      fields = Map.merge(row(root), %{"transfer_id" => token, "slug" => slug})
      assert %{"error" => "unsafe_path"} = request(channel, "export_commit", fields)
      refute File.exists?(Path.join(skill, ".backplane-host-agent"))
      assert %{"ok" => true} = request(channel, "export_close", %{"transfer_id" => token})
    end
  end

  test "a refreshed inactive inventory invalidates the commit without crashing",
       %{root: root, skill: skill, channel: channel} do
    {_inventory, entries} = SkillActions.snapshot(reset_inventory([root]))
    {:noreply, channel} = AgentChannel.handle_info({SkillActions, :report, entries}, channel)
    assert %{"result" => %{"transfer_id" => token}} = request(channel, "export", row(root))
    {_inventory, entries} = SkillActions.snapshot(inventory([root]))
    {:noreply, channel} = AgentChannel.handle_info({SkillActions, :report, entries}, channel)
    fields = Map.merge(row(root), %{"transfer_id" => token, "slug" => @name})
    assert %{"error" => "stale_skill"} = request(channel, "export_commit", fields)
    refute File.exists?(Path.join(skill, ".backplane-host-agent"))
    assert %{"ok" => true} = request(channel, "export_close", %{"transfer_id" => token})
  end

  test "a configured alias for a directory can adopt a real skill below that directory",
       %{root: root, skill: skill, tmp_dir: tmp, channel: channel} do
    linked_root = Path.join(tmp, "configured-alias")
    File.ln_s!(root, linked_root)
    {_inventory, entries} = SkillActions.snapshot(reset_inventory([linked_root]))
    {:noreply, channel} = AgentChannel.handle_info({SkillActions, :report, entries}, channel)
    assert %{"result" => %{"transfer_id" => token}} = request(channel, "export", row(linked_root))
    fields = Map.merge(row(linked_root), %{"transfer_id" => token, "slug" => @name})

    assert %{"ok" => true, "result" => %{"managed" => true}} =
             request(channel, "export_commit", fields)

    assert Installer.managed?(skill, "local")
  end

  test "an exported directory link cannot mark its target as managed",
       %{tmp_dir: tmp, root: root, skill: skill, channel: channel} do
    links = Path.join(tmp, "linked-root")
    File.mkdir!(links)
    File.ln_s!(skill, Path.join(links, @name))
    {_inventory, entries} = SkillActions.snapshot(reset_inventory([root, links]))
    {:noreply, channel} = AgentChannel.handle_info({SkillActions, :report, entries}, channel)
    assert %{"result" => %{"transfer_id" => token}} = request(channel, "export", row(links))
    fields = Map.merge(row(links), %{"transfer_id" => token, "slug" => @name})
    assert %{"error" => "unsafe_path"} = request(channel, "export_commit", fields)
    refute File.exists?(Path.join(skill, ".backplane-host-agent"))
  end

  test "adoption preserves an existing foreign or linked ownership marker",
       %{root: root, skill: skill, channel: channel, tmp_dir: tmp} do
    marker = Path.join(skill, ".backplane-host-agent")
    foreign = Path.join(tmp, "foreign-marker")
    File.write!(foreign, "foreign")
    File.ln_s!(foreign, marker)
    {_inventory, entries} = SkillActions.snapshot(reset_inventory([root]))
    {:noreply, channel} = AgentChannel.handle_info({SkillActions, :report, entries}, channel)
    assert %{"result" => %{"transfer_id" => token}} = request(channel, "export", row(root))
    fields = Map.merge(row(root), %{"transfer_id" => token, "slug" => @name})
    assert %{"error" => "unsafe_path"} = request(channel, "export_commit", fields)
    assert File.read!(foreign) == "foreign"
    assert {:ok, ^foreign} = File.read_link(marker)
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

  test "initialization stages links and real directories together before sync",
       %{tmp_dir: tmp, root: root, skill: skill} do
    links = Path.join(tmp, "z-links")
    File.mkdir!(links)
    link = Path.join(links, @name)
    File.ln_s!(skill, link)
    inventory = reset_inventory([root, links])
    {%{"reset_revision" => revision}, _} = SkillActions.snapshot(inventory)

    assert {:ok, :synced} =
             SkillActions.reset(inventory, revision, fn ->
               assert {:error, :enoent} = File.lstat(skill)
               assert {:error, :enoent} = File.lstat(link)
               {:ok, :synced}
             end)

    assert File.ls!(root) == []
    assert File.ls!(links) == []
  end

  test "a refreshed same-name replacement invalidates the entire preview",
       %{tmp_dir: tmp, root: root, skill: skill} do
    first = Path.join(tmp, "a-first")
    File.mkdir_p!(Path.join(first, @name))
    first_file = Path.join([first, @name, "SKILL.md"])
    File.write!(first_file, "# Keep")
    inventory = reset_inventory([first, root])
    {%{"reset_revision" => revision}, _} = SkillActions.snapshot(inventory)
    File.rename!(skill, Path.join(tmp, "original"))
    File.mkdir!(skill)
    File.write!(Path.join(skill, "SKILL.md"), "replacement")

    assert {:error, :inventory_changed} =
             SkillActions.reset(inventory, revision, fn -> flunk("unexpected sync") end)

    assert File.read!(first_file) == "# Keep"
    assert File.read!(Path.join(skill, "SKILL.md")) == "replacement"
  end

  test "failed sync restores staged skills without overwriting new installations",
       %{root: root, skill: skill} do
    inventory = reset_inventory([root])
    {%{"reset_revision" => revision}, _} = SkillActions.snapshot(inventory)
    original = File.read!(Path.join(skill, "SKILL.md"))

    assert {:error, :sync_failed} =
             SkillActions.reset(inventory, revision, fn -> {:error, :sync_failed} end)

    assert File.read!(Path.join(skill, "SKILL.md")) == original
    assert File.ls!(root) == [@name]

    assert {:error, :recovery_needed} =
             SkillActions.reset(inventory, revision, fn ->
               File.mkdir!(skill)
               File.write!(Path.join(skill, "SKILL.md"), "new")
               {:error, :sync_failed}
             end)

    assert File.read!(Path.join(skill, "SKILL.md")) == "new"

    assert [backup] =
             Path.wildcard(Path.join(root, ".backplane-skill-*/**/SKILL.md"), match_dot: true)

    assert File.read!(backup) == original
  end

  test "incomplete or inactive inventories cannot authorize a reset", %{root: root, skill: skill} do
    good = reset_inventory([root])
    {%{"reset_revision" => revision}, _} = SkillActions.snapshot(good)

    for inventory <- [
          %{good | "truncated" => true},
          %{good | "active_directories" => []},
          %{good | "directories" => []},
          put_in(good, ["directories", Access.at(0), "status"], "unavailable")
        ] do
      assert {:error, :inventory_changed} =
               SkillActions.reset(inventory, revision, fn -> flunk("unexpected sync") end)

      assert File.dir?(skill)
    end
  end

  defp reset_inventory(roots) do
    Map.merge(inventory(roots), %{"active_directories" => roots, "truncated" => false})
  end

  defp report(roots) do
    {_inventory, entries} = SkillActions.snapshot(inventory(roots))
    entries
  end

  defp inventory(roots) do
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
