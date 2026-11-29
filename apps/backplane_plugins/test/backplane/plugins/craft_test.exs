defmodule Backplane.Plugins.CraftTest do
  use BackplanePlugins.DataCase, async: false
  alias Backplane.PluginProtocol.{Archive, Manifest}
  alias Backplane.Plugins
  alias Backplane.Plugins.{Craft, Marketplaces}

  @manifest %{"$schema" => Manifest.schema(), "name" => "made-here", "version" => "1"}
  @custom %{
    "$schema" => "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json",
    "mcpServers" => %{"custom" => %{"type" => "stdio", "command" => "echo"}}
  }

  test "an imported plugin with malformed MCP JSON can be repaired in a new candidate" do
    files = %{"plugin.json" => Formata.JSON.encode!(@manifest), "mcp.json" => "{broken"}
    {:ok, base} = Plugins.import_files(files)
    assert {:ok, %{mcp: "{broken"}} = Craft.draft(base.plugin_id)

    assert {:ok, repaired} =
             Craft.revise(base.plugin_id, base.id, @manifest, [], [], %{mcp: @custom})

    assert {:ok, %{"mcp.json" => "{broken"}} =
             Archive.unpack(Plugins.get_release(base.id).artifact)

    assert {:ok, %{"mcp.json" => bytes}} = Archive.unpack(repaired.artifact)
    assert Formata.JSON.decode!(bytes) == @custom
  end

  test "a new candidate preserves bundled files and modes while marketplace and channel stay pinned" do
    files = %{
      "plugin.json" => Formata.JSON.encode!(@manifest, pretty: true),
      "assets/data.bin" => <<1, 2, 3>>,
      "skills/legacy/SKILL.md" =>
        "---\nname: legacy\ndescription: Legacy skill\n---\n\nUse legacy.",
      "skills/legacy/run" => "#!/bin/sh\n",
      ".codex-plugin/plugin.json" => ~s({"name":"made-here"})
    }

    {:ok, bytes} = Archive.pack(files, modes: %{"skills/legacy/run" => 0o755})
    assert {:ok, original} = Craft.import_archive(bytes, "team")
    {:ok, _} = Plugins.publish_release(original.id)
    {:ok, _} = Marketplaces.create(%{slug: "team", release_ids: [original.id]})

    assert {:ok, draft} = Craft.draft(original.plugin_id)
    assert draft.plugin.publisher == "team"
    assert draft.manifest == @manifest
    assert draft.release_id == original.id
    assert draft.skills == []
    assert draft.mcp == nil

    assert {:ok, same} =
             Craft.revise(original.plugin_id, draft.release_id, draft.manifest, [], [], %{})

    assert same.id == original.id

    assert {:ok, next} =
             Craft.revise(
               original.plugin_id,
               original.id,
               %{@manifest | "version" => "2"},
               [],
               [],
               %{}
             )

    assert next.plugin_id == original.plugin_id
    assert next.id != original.id
    refute next.published_at
    assert {:ok, %{files: edited, modes: modes}} = Archive.unpack_with_metadata(next.artifact)
    assert Map.delete(edited, "plugin.json") == Map.delete(files, "plugin.json")
    assert modes["skills/legacy/run"] == 0o755
    assert {:ok, %{release_id: market_id}} = Plugins.resolve(original.plugin_id)
    assert market_id == original.id
    assert {:ok, [%{release_id: ^market_id}]} = Marketplaces.catalog("team")
    assert {:ok, %{release_id: latest_id}} = Craft.draft(original.plugin_id)
    assert latest_id == next.id
  end

  @tag :tmp_dir
  test "draft restores service inputs and changing them removes only their own files", %{
    tmp_dir: dir
  } do
    name = "craft-" <> String.replace(Ecto.UUID.generate(), "-", "")
    archive = Path.join(dir, "skill.tar.gz")

    entries = [
      {String.to_charlist(name <> "/SKILL.md"),
       "---\nname: #{name}\ndescription: Craft test\n---\n\nSkill"},
      {String.to_charlist(name <> "/assets/example"), "contents"}
    ]

    assert :ok = :erl_tar.create(String.to_charlist(archive), entries, [:compressed])
    {:ok, skill} = Backplane.Skills.Ingest.ingest(archive)
    on_exit(fn -> Backplane.Skills.Blob.delete(skill.archive_ref) end)

    pin = %{"skill_id" => skill.id, "revision" => skill.current_revision, "name" => name}
    attrs = %{mcp: @custom, api_base_url: "http://localhost:4220"}

    assert {:ok, original} = Craft.create(@manifest, [pin], [""], attrs)
    assert {:ok, draft} = Craft.draft(original.plugin_id)
    assert draft.skills == [pin]
    assert draft.mcp_endpoints == [""]
    assert draft.mcp == @custom

    assert {:ok, same} =
             Craft.revise(
               original.plugin_id,
               original.id,
               @manifest,
               draft.skills,
               draft.mcp_endpoints,
               attrs
             )

    assert same.id == original.id

    assert {:ok, revised} =
             Craft.revise(original.plugin_id, original.id, @manifest, [], [], %{mcp: draft.mcp})

    assert {:ok, files} = Archive.unpack(revised.artifact)
    refute Map.has_key?(files, "skills/#{name}/SKILL.md")
    refute Map.has_key?(files, "skills/#{name}/assets/example")
    assert Formata.JSON.decode!(files["mcp.json"]) == @custom
    assert {:ok, original_files} = Archive.unpack(original.artifact)
    assert original_files["skills/#{name}/assets/example"] == "contents"

    assert Map.has_key?(
             Formata.JSON.decode!(original_files["mcp.json"])["mcpServers"],
             "backplane"
           )
  end

  test "creation and editing respect local ownership, identity and the chosen base version" do
    {:ok, source} =
      Plugins.create_source(%{name: "External", url: "https://github.com/example/plugins"})

    prefix = "source:" <> source.id
    files = %{"plugin.json" => Formata.JSON.encode!(@manifest)}

    {:ok, external} =
      Plugins.import_files(files, %{
        publisher: source.name,
        identity: prefix <> "/made-here",
        source_id: source.id
      })

    refute Craft.local?(Plugins.get_plugin(external.plugin_id))
    assert {:error, :not_found} = Craft.draft(external.plugin_id)
    assert {:ok, _} = Plugins.delete_source(source)
    refute Craft.local?(Plugins.get_plugin(external.plugin_id))

    assert {:error, :not_found} =
             Craft.revise(external.plugin_id, external.id, @manifest, [], [], %{})

    {:ok, bytes} = Archive.pack(files)
    assert {:error, :invalid_publisher} = Craft.import_archive(bytes, prefix)
    assert {:error, :invalid_publisher} = Craft.create(@manifest, [], [], %{publisher: prefix})

    assert {:ok, local} =
             Craft.create(@manifest, [], [], %{
               identity: prefix <> "/made-here",
               source_id: source.id
             })

    assert Craft.local?(Plugins.get_plugin(local.plugin_id))
    assert local.plugin_id != external.plugin_id
    assert {:error, :plugin_exists} = Craft.import_archive(bytes, "local")
    assert {:error, :plugin_exists} = Craft.create(@manifest, [], [], %{})

    assert {:error, :not_found} =
             Craft.revise(local.plugin_id, external.id, @manifest, [], [], %{})

    assert {:error, :plugin_name_mismatch} =
             Craft.revise(
               local.plugin_id,
               local.id,
               %{@manifest | "name" => "other"},
               [],
               [],
               %{}
             )
  end
end
