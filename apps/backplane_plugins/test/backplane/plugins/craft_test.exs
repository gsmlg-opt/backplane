defmodule Backplane.Plugins.CraftTest do
  use BackplanePlugins.DataCase, async: false
  alias Backplane.PluginProtocol.{Archive, Manifest}
  alias Backplane.Plugins

  alias Backplane.Plugins.{
    Build,
    Builds,
    Craft,
    MarketplaceGit,
    Marketplaces,
    PackageDiff,
    SkillUsage
  }

  alias Backplane.Repo
  alias Backplane.Skills.{Host, Ingest, Publication, Skill}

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
    refute Plugins.get_plugin(external.plugin_id)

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

  @tag :tmp_dir
  test "review upgrades from A keep both markets, stable and Y pinned even with a newer C", %{
    tmp_dir: dir
  } do
    {skill, r7} = review(dir, "seven")

    host =
      Repo.insert!(%Host{
        name: "direct-review",
        skill_selection: %{"mode" => "selected", "include" => [skill.id]}
      })

    manifest = Map.put(@manifest, "extensions", %{"example.org" => %{"kept" => true}})
    attrs = %{file_modes: %{"bin/tool" => 0o755}}
    files = %{"bin/tool" => "tool", "mcp.json" => Formata.JSON.encode!(@custom, pretty: true)}

    assert {:ok, a} = Plugins.compose(manifest, [r7], files, attrs)
    assert {:ok, y} = Craft.create(%{@manifest | "name" => "other"}, [r7], [], %{})
    assert {:ok, _} = Plugins.publish_release(a.id)
    assert {:ok, _} = Marketplaces.update(Marketplaces.backplane!(), %{release_ids: [a.id]})
    assert {:ok, _} = Marketplaces.create(%{slug: "second", release_ids: [a.id]})

    {updated, r8} = review(dir, "eight")
    refute r7["revision"] == r8["revision"]
    assert [%Host{id: id}] = SkillUsage.direct_hosts(updated)
    assert id == host.id

    assert %{rows: rows, builds: 2, releases: 2, plugins: 2} =
             SkillUsage.page(skill.id, r7["revision"])

    usage = Enum.find(rows, &(&1.release_id == a.id))

    assert Enum.sort(Enum.map(usage.markets, &{&1.slug, &1.state})) == [
             {"backplane", :active},
             {"second", :active}
           ]

    assert %{total: 0} = SkillUsage.page(skill.id, r8["revision"])

    assert {:ok, c} = Craft.revise(a.plugin_id, a.id, %{manifest | "version" => "3"}, [], [], %{})
    assert {:ok, draft} = Craft.draft(a.plugin_id, a.id)
    assert draft.skills == [r7]

    assert {:ok, %{changes: [change]}} =
             Craft.preview(a.plugin_id, a.id, draft.manifest, [r8], [], %{})

    assert change.path == "skills/review/assets/example"
    assert change.kind == :resource
    assert change.text =~ "- seven"
    assert change.text =~ "+ eight"
    assert length(Plugins.list_releases(a.plugin_id)) == 2

    review(dir, "nine")
    assert {:ok, b} = Craft.revise(a.plugin_id, a.id, draft.manifest, [r8], [], %{})
    assert b.manifest == manifest
    refute b.id in [a.id, c.id]
    refute b.published_at
    assert {:ok, candidate} = Archive.unpack_with_metadata(b.artifact)
    assert candidate.files["skills/review/assets/example"] == "eight"
    assert candidate.files["mcp.json"] == files["mcp.json"]
    assert candidate.modes["bin/tool"] == 0o755
    assert [build] = Builds.list(b.id)
    assert build.base_release_id == a.id
    assert build.base_build_id == draft.build_id
    assert Builds.pins(build.inputs) == [r8]

    assert {:error, :component_collision} =
             Craft.revise(a.plugin_id, a.id, manifest, [r8, r8], [], %{})

    assert Plugins.get_release(y.id).artifact == y.artifact
    assert Plugins.get_release(a.id).artifact == a.artifact
    assert {:ok, %{release_id: stable}} = Plugins.resolve(a.plugin_id)
    assert stable == a.id

    for slug <- ["backplane", "second"] do
      assert {:ok, [%{release_id: ^stable}]} = Marketplaces.catalog(slug)
    end

    {:ok, initial} = Marketplaces.catalog("backplane")
    assert {:ok, refs} = MarketplaceGit.serve("backplane", initial, :advertise, "")
    editor = Marketplaces.editor(Marketplaces.backplane!())
    {:ok, preview} = Marketplaces.preview_selection(editor, %{b.plugin_id => b.id})
    assert {:ok, promoted} = Marketplaces.apply_change(preview)
    assert {:ok, [selected] = current} = Marketplaces.catalog("backplane")
    assert selected.release_id == b.id
    refute selected.published_at
    assert {:ok, changed} = MarketplaceGit.serve("backplane", current, :advertise, "")
    refute changed == refs
    assert {:ok, bytes} = Marketplaces.artifact_by_digest("backplane", b.artifact_digest, b.id)
    assert bytes == b.artifact
    assert {:error, :not_found} = Plugins.artifact(b.plugin_id, b.id)
    assert {:ok, [%{release_id: ^stable}]} = Marketplaces.catalog("second")
    assert {:ok, %{release_id: ^stable}} = Plugins.resolve(a.plugin_id)
    assert {:ok, _} = Marketplaces.update(promoted, %{release_ids: [a.id]})
    assert {:ok, ^refs} = MarketplaceGit.serve("backplane", initial, :advertise, "")

    assert {:error, :not_found} =
             Marketplaces.artifact_by_digest("backplane", b.artifact_digest, b.id)

    assert Plugins.get_release(y.id).artifact == y.artifact
  end

  @tag :tmp_dir
  test "identical bytes from distinct sources retain disjoint build identities and idempotent retries",
       %{tmp_dir: dir} do
    {skill, pin} = review(dir, "shared")

    second =
      Repo.insert!(%Skill{
        id: "skill/second",
        slug: "second",
        name: skill.name,
        content: skill.content,
        archive_ref: skill.archive_ref,
        source_kind: "archive"
      })

    {:ok, _} = Publication.publish_existing(second, Path.join(dir, "review.tar.gz"))
    other = %{pin | "skill_id" => second.id}

    assert {:ok, a} = Plugins.compose(@manifest, [pin])
    assert {:ok, b} = Plugins.compose(@manifest, [other])
    assert {:ok, _} = Plugins.compose(@manifest, [other])
    assert a.id == b.id
    assert [first, second_build] = Builds.list(a.id)
    assert Builds.pins(first.inputs) == [pin]
    assert Builds.pins(second_build.inputs) == [other]
    assert {:error, :ambiguous_build} = Craft.draft(a.plugin_id, a.id)
    assert {:error, :ambiguous_build} = Craft.revise(a.plugin_id, a.id, @manifest, [], [], %{})
    assert {:error, :invalid_build} = Craft.draft(a.plugin_id, a.id, Ecto.UUID.generate())
    assert {:ok, %{skills: [^other]}} = Craft.draft(a.plugin_id, a.id, second_build.id)

    assert {:ok, same} =
             Craft.revise(a.plugin_id, a.id, @manifest, [other], [], %{build_id: second_build.id})

    assert same.id == a.id
    assert Builds.list(a.id) == [first, second_build]

    assert {:error, :component_collision} =
             Craft.revise(a.plugin_id, a.id, @manifest, [pin], [], %{build_id: second_build.id})

    assert %{rows: [%{build_id: build}]} = SkillUsage.page(second.id)
    assert build == second_build.id
    assert Plugins.list_channels() == []
  end

  @tag :tmp_dir
  test "mounts can be retained independently when a source disappears", %{tmp_dir: dir} do
    {skill, pin} = review(dir, "bundled")
    other = %{pin | "name" => "second-mount"}
    assert {:ok, base} = Craft.create(@manifest, [pin, other], [], %{})

    assert %{total: 2, plugins: 1, releases: 1, builds: 1, rows: [_]} =
             SkillUsage.page(skill.id, nil, page_size: 1)

    assert {:ok, _} = Backplane.Skills.delete(skill)
    assert {:ok, next} = Craft.revise(base.plugin_id, base.id, @manifest, [other], [], %{})
    assert {:ok, files} = Archive.unpack(next.artifact)
    assert files["skills/second-mount/assets/example"] == "bundled"
    refute files["skills/review/assets/example"]
    assert [%{inputs: [input]}] = Builds.list(next.id)
    assert input.skill_id == skill.id

    assert input.artifact_digest ==
             String.replace_prefix(skill.archive_ref, "sha256/", "sha256:")
             |> String.trim_trailing(".tar.gz")

    assert {:error, :revision_unavailable} =
             Craft.revise(
               next.plugin_id,
               next.id,
               @manifest,
               [%{other | "revision" => "unavailable"}],
               [],
               %{}
             )
  end

  @tag :tmp_dir
  test "the first unchanged save before the scan preserves a single historical build", %{
    tmp_dir: dir
  } do
    {_, pin} = review(dir, "original")
    {:ok, base} = Plugins.compose(@manifest, [pin])
    [previous] = Builds.list(base.id)
    Repo.delete!(previous)

    assert {:ok, draft} = Craft.draft(base.plugin_id, base.id)
    assert draft.skills == [pin]
    assert {:ok, same} = Craft.revise(base.plugin_id, base.id, @manifest, draft.skills, [], %{})
    assert same.id == base.id
    assert %{recorded: 0, unknown: 0, failed: 0} = Builds.backfill()

    assert [
             %Build{
               original: true,
               base_release_id: nil,
               inputs: [%{evidence: "verified_history"}]
             }
           ] =
             Builds.list(base.id)
  end

  @tag :tmp_dir
  test "a resumable scan verifies complete packages and never guesses a skill from its name", %{
    tmp_dir: dir
  } do
    {skill, pin} = review(dir, "verified")
    {:ok, base} = Plugins.compose(@manifest, [pin])
    {:ok, files} = Archive.unpack(base.artifact)
    {:ok, bundled} = Plugins.import_files(files, %{publisher: "external"})

    {:ok, unknown} =
      Plugins.import_files(Map.put(files, "skills/review/assets/example", "different"), %{
        publisher: "wrong",
        provenance: base.provenance
      })

    for release <- [base, bundled, unknown],
        build <- Builds.list(release.id),
        do: Repo.delete!(build)

    assert %{cursor: cursor} = Builds.backfill(limit: 1)
    assert is_binary(cursor)
    assert %{cursor: nil, failed: 0} = Builds.backfill(after: cursor)
    assert %{recorded: 0, failed: 0, unknown: 0} = Builds.backfill()
    assert [%Build{inputs: [%{evidence: "verified_history"}]}] = Builds.list(base.id)
    assert [%Build{inputs: [%{kind: "bundled", skill_id: nil}]}] = Builds.list(bundled.id)
    assert [%Build{inputs: [%{kind: "unknown", skill_id: nil}]}] = Builds.list(unknown.id)
    assert %{plugins: 1, builds: 1} = SkillUsage.page(skill.id)

    for release <- [base, bundled, unknown] do
      assert Plugins.get_release(release.id).artifact_digest == release.artifact_digest
      refute Plugins.get_release(release.id).published_at
    end
  end

  test "review bounds output, redacts configuration, and compares permissions, policy and binary data" do
    before = %{
      files: %{
        "mcp.json" => "sensitive",
        "bin/run" => "x",
        "skills/review/SKILL.md" => "---\nname: review\n---\n"
      },
      modes: %{"bin/run" => 0o644}
    }

    changed = %{
      files: %{
        "mcp.json" => "private",
        "bin/run" => "x",
        "image" => <<255>>,
        "skills/review/SKILL.md" => "---\ndisable-model-invocation: true\n---\n"
      },
      modes: %{"bin/run" => 0o755}
    }

    report = PackageDiff.compare(before, changed)

    assert [
             %{kind: :script, old_mode: "0644", new_mode: "0755"},
             %{text: :digest_only, new_digest: digest},
             %{kind: :mcp, text: :redacted},
             %{invocation: {:automatic, :manual}}
           ] = report.changes

    assert digest == Archive.digest(<<255>>)
    refute inspect(report) =~ "private"
    files = Map.new(1..103, &{"item-#{&1}", "x"})

    assert %{omitted: 3} =
             PackageDiff.compare(%{files: %{}, modes: %{}}, %{files: files, modes: %{}})
  end

  defp review(dir, resource) do
    path = Path.join(dir, "review.tar.gz")

    entries = [
      {~c"review/SKILL.md", "---\nname: review\ndescription: Review changes\n---\n\nReview."},
      {~c"review/assets/example", resource}
    ]

    :ok = :erl_tar.create(String.to_charlist(path), entries, [:compressed])
    {:ok, skill} = Ingest.ingest(path)
    on_exit(fn -> Backplane.Skills.Blob.delete(skill.archive_ref) end)
    {skill, %{"skill_id" => skill.id, "revision" => skill.current_revision, "name" => "review"}}
  end
end
