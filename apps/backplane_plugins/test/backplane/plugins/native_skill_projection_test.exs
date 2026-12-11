defmodule Backplane.Plugins.NativeSkillProjectionTest do
  use ExUnit.Case, async: true

  alias Backplane.PluginProtocol
  alias Backplane.PluginProtocol.Skill.Projection
  alias Backplane.Plugins.{NativeSkills, Package}

  @moduletag :tmp_dir

  test "native structured metadata projects losslessly while retaining invocation and tool restrictions" do
    original =
      document(
        "sample",
        "metadata:\n  tags: [demo]\n  version: 2\n  details: {preview: false}\nallowed-tools: [Read, 'Bash(git:*)']\ndisable-model-invocation: true\nuser-invocable: false\n",
        "Read scripts/check.sh and data/example.bin.\r\n"
      )

    files =
      native(%{
        "skills/sample/SKILL.md" => original,
        "skills/sample/scripts/check.sh" => "echo checked\n",
        "skills/sample/data/example.bin" => <<0, 255, 7>>
      })

    modes = %{"skills/sample/scripts/check.sh" => 0o755}

    assert {:ok, normalized, normalized_modes} = Package.normalize(files, modes)
    assert {:ok, package} = PluginProtocol.load(normalized)
    assert package.diagnostics == []
    assert [skill] = package.skills
    assert skill.name == "sample"
    assert skill.body == "Read scripts/check.sh and data/example.bin.\r\n"

    assert skill.metadata["metadata"] == %{
             "tags" => ~s(["demo"]),
             "version" => "2",
             "details" => ~s({"preview":false})
           }

    assert skill.metadata["allowed-tools"] == "Read Bash(git:*)"
    assert skill.metadata["disable-model-invocation"] == true
    assert skill.metadata["user-invocable"] == false
    assert normalized[".backplane/native/skills/sample/SKILL.md"] == original
    assert normalized["skills/sample/data/example.bin"] == <<0, 255, 7>>
    assert normalized_modes["skills/sample/scripts/check.sh"] == 0o755
    assert normalized_modes[".backplane/native/skills/sample/SKILL.md"] == 0o644
    refute Map.has_key?(normalized, ".backplane/native/skills/skills/sample/SKILL.md")
    assert {:ok, ^normalized, ^normalized_modes} = Package.normalize(normalized, normalized_modes)
  end

  test "a declared identity relocates the whole resource tree and leaves the native paths intact" do
    original = document("code-review", "", "Use scripts/check.sh and references/guide.md.\n")

    files =
      native(%{
        "skills/coderabbit-review/SKILL.md" => original,
        "skills/coderabbit-review/scripts/check.sh" => "echo check",
        "skills/coderabbit-review/references/guide.md" => "guide",
        "skills/healthy/SKILL.md" => document("healthy")
      })

    modes = %{"skills/coderabbit-review/scripts/check.sh" => 0o755}

    assert {:ok, normalized, modes} = Package.normalize(files, modes)
    assert Map.take(normalized, Map.keys(files)) == files
    assert {:ok, package} = PluginProtocol.load(normalized)
    assert Enum.map(package.skills, & &1.name) == ["code-review", "healthy"]
    assert package.diagnostics == []
    assert normalized["skills/code-review/scripts/check.sh"] == "echo check"
    assert normalized["skills/code-review/references/guide.md"] == "guide"
    assert modes["skills/code-review/scripts/check.sh"] == 0o755
    assert normalized["skills/code-review/SKILL.md"] == original
  end

  test "selected custom roots retain originals and resources through identity and metadata projection" do
    source = "library/review/SKILL.md"
    original = document("code-review", "metadata:\n  tags: [review]\n")

    files =
      native(%{source => original, "library/review/scripts/check.sh" => "echo review"}, %{
        "skills" => "./library"
      })

    assert {:ok, normalized, modes} =
             Package.normalize(files, %{"library/review/scripts/check.sh" => 0o755})

    assert normalized[source] == original
    assert normalized["skills/review/SKILL.md"] == original
    assert normalized["skills/code-review/scripts/check.sh"] == "echo review"
    assert modes["skills/code-review/scripts/check.sh"] == 0o755

    assert {:ok, %{skills: [%{name: "code-review"}], diagnostics: []}} =
             PluginProtocol.load(normalized)
  end

  test "unrepresentable fields retain bytes and report their component and field while a sibling loads" do
    bad = %{
      "skills/zotero/SKILL.md" => document("Zotero"),
      "skills/long-description/SKILL.md" =>
        document("long-description", "", "Body.", String.duplicate("x", 1071)),
      "skills/stripe-directory/SKILL.md" =>
        document("stripe-directory", "allowed-tools: ['Bash(stripe directory *)']\n"),
      "skills/bad-invocation/SKILL.md" =>
        document("bad-invocation", "disable-model-invocation: 'false'\n")
    }

    files = native(Map.put(bad, "skills/healthy/SKILL.md", document("healthy")))
    assert {:ok, normalized} = Package.normalize(files)
    assert Map.take(normalized, Map.keys(files)) == files
    assert {:ok, package} = PluginProtocol.load(normalized)
    assert [%{name: "healthy"}] = package.skills

    assert Enum.map(package.diagnostics, &{&1.path, &1.field, &1.component}) == [
             {"skills/bad-invocation/SKILL.md", "disable-model-invocation", "skill"},
             {"skills/long-description/SKILL.md", "description", "skill"},
             {"skills/stripe-directory/SKILL.md", "allowed-tools", "skill"},
             {"skills/zotero/SKILL.md", "name", "skill"}
           ]
  end

  test "all colliding declared identities are isolated, including an otherwise portable canonical source" do
    files =
      native(%{
        "skills/a/SKILL.md" => document("shared"),
        "skills/b/SKILL.md" => document("shared"),
        "skills/shared/SKILL.md" => document("shared"),
        "skills/healthy/SKILL.md" => document("healthy")
      })

    assert {:ok, normalized} = Package.normalize(files)
    assert Map.take(normalized, Map.keys(files)) == files
    assert {:ok, package} = PluginProtocol.load(normalized)
    assert [%{name: "healthy"}] = package.skills
    assert length(package.diagnostics) == 3

    assert Enum.all?(
             package.diagnostics,
             &(&1.code == :native_skill_name_collision and &1.field == "name")
           )
  end

  test "relocated identities cannot claim any existing destination subtree" do
    for destination <- ["skills/projected/unrelated.txt", "skills/projected/SKILL.md/entry"] do
      files =
        native(%{
          "skills/source/SKILL.md" => document("projected"),
          "skills/source/related.txt" => "same",
          destination => "owned",
          "skills/healthy/SKILL.md" => document("healthy")
        })

      assert {:ok, normalized} = Package.normalize(files)
      assert Map.take(normalized, Map.keys(files)) == files
      assert {:ok, package} = PluginProtocol.load(normalized)
      assert [%{name: "healthy"}] = package.skills

      assert [%{code: :native_skill_destination_collision, field: "resources"}] =
               package.diagnostics
    end
  end

  test "reserved backup files, ancestors and descendants become component errors" do
    for occupied <- [
          ".backplane",
          ".backplane/native/skills/sample/SKILL.md",
          ".backplane/native/skills/sample/SKILL.md/entry"
        ] do
      files =
        native(%{
          "skills/sample/SKILL.md" => document("sample", "metadata:\n  tags: [demo]\n"),
          occupied => "owned",
          "skills/healthy/SKILL.md" => document("healthy")
        })

      assert {:ok, normalized} = Package.normalize(files)
      assert Map.take(normalized, Map.keys(files)) == files
      assert {:ok, package} = PluginProtocol.load(normalized)
      assert [%{name: "healthy"}] = package.skills
      assert [%{code: :native_skill_backup_collision, field: "content"}] = package.diagnostics
    end
  end

  test "projection preserves multiline frontmatter values and CRLF body bytes" do
    original =
      <<0xEF, 0xBB, 0xBF>> <>
        "---\r\nname: sample\r\ndescription: |\r\n  First line.\r\n  Second line.\r\nmetadata:\r\n  count: 2\r\n---\r\nBody.\r\n\r\n"

    assert {:ok, normalized} = Package.normalize(native(%{"skills/sample/SKILL.md" => original}))
    assert {:ok, %{skills: [skill], diagnostics: []}} = PluginProtocol.load(normalized)
    assert skill.description == "First line.\nSecond line.\n"
    assert skill.body == "Body.\r\n\r\n"
    assert normalized[".backplane/native/skills/sample/SKILL.md"] == original
  end

  test "ordinary portable packages retain strict validation" do
    files = %{
      "plugin.json" => portable_manifest(),
      "skills/sample/SKILL.md" => document("sample", "metadata:\n  version: 1\n")
    }

    assert {:ok, ^files} = Package.normalize(files)

    assert {:ok, %{skills: [], diagnostics: [%{code: :invalid_skill, field: "metadata"}]}} =
             PluginProtocol.load(files)
  end

  test "new identity, backup and resource paths respect USTAR while preserving siblings" do
    long_greek = String.duplicate("ἀ", 64)
    backup_greek = String.duplicate("ἀ", 49)
    long_ascii = String.duplicate("a", 64)

    cases = [
      {"skills/source/SKILL.md", document(long_greek), %{}, "name"},
      {"skills/" <> backup_greek <> "/SKILL.md",
       document(backup_greek, "metadata:\n  tags: [demo]\n"), %{}, "content"},
      {"skills/source/SKILL.md", document(long_ascii),
       %{("skills/source/" <> String.duplicate("r", 100) <> "/guide.txt") => "Guide."},
       "resources"}
    ]

    for {path, original, resources, field} <- cases do
      files =
        native(
          Map.merge(resources, %{
            path => original,
            "skills/healthy/SKILL.md" => document("healthy")
          })
        )

      assert {:ok, _original_artifact} = PluginProtocol.Archive.pack(files)
      assert {:ok, normalized} = Package.normalize(files)
      assert Map.take(normalized, Map.keys(files)) == files
      assert {:ok, _artifact} = PluginProtocol.Archive.pack(normalized)
      assert {:ok, package} = PluginProtocol.load(normalized)
      assert [%{name: "healthy"}] = package.skills
      assert [%{code: :native_skill_archive_path_limit, field: ^field}] = package.diagnostics
    end

    assert PluginProtocol.Skill.valid_name?(long_greek)
    refute PluginProtocol.Archive.path_supported?("skills/" <> long_greek <> "/SKILL.md")
    refute PluginProtocol.Archive.path_supported?("../outside")
    assert PluginProtocol.Archive.path_supported?("skills/healthy/SKILL.md")
  end

  test "an unrepresentable native document obtains a new artifact digest with one precise diagnostic" do
    original = document("Zotero", "disable-model-invocation: true\n")
    assert {:ok, normalized} = Package.normalize(native(%{"skills/zotero/SKILL.md" => original}))
    manifest = Formata.JSON.decode!(normalized["plugin.json"])
    [record] = manifest["extensions"][NativeSkills.extension()]["skills"]
    assert record["invalid_field"] == "name"
    assert record["original_sha256"] == Projection.digest(original)
    assert normalized["skills/zotero/SKILL.md"] == original

    assert {:ok, %{skills: [], diagnostics: [%{code: :invalid_skill, field: "name"}]}} =
             PluginProtocol.load(normalized)

    previous =
      Map.put(normalized, "plugin.json", Formata.JSON.encode!(Map.delete(manifest, "extensions")))

    assert {:ok, previous_artifact} = PluginProtocol.Archive.pack(previous)
    assert {:ok, corrected_artifact} = PluginProtocol.Archive.pack(normalized)

    refute PluginProtocol.Archive.digest(previous_artifact) ==
             PluginProtocol.Archive.digest(corrected_artifact)
  end

  test "unrelated documents and duplicated records cannot be hidden by a projection index" do
    files =
      native(%{
        "skills/source/SKILL.md" => document("projected"),
        "skills/healthy/SKILL.md" => document("healthy")
      })

    assert {:ok, normalized} = Package.normalize(files)
    manifest = Formata.JSON.decode!(normalized["plugin.json"])
    index = manifest["extensions"][NativeSkills.extension()]
    [record] = index["skills"]

    for records <- [[Map.put(record, "document", "skills/healthy/SKILL.md")], [record, record]] do
      changed = put_in(manifest, ["extensions", NativeSkills.extension(), "skills"], records)
      tampered = Map.put(normalized, "plugin.json", Formata.JSON.encode!(changed))
      {ignored, diagnostics} = PluginProtocol.Skill.native_projection(changed, tampered)
      assert MapSet.size(ignored) == 0
      assert [%{code: :invalid_native_skill_projection}] = diagnostics
      assert {:ok, package} = PluginProtocol.load(tampered)
      assert Enum.any?(package.skills, &(&1.name == "healthy"))
    end
  end

  test "file-map and directory discovery agree for preserved and projected documents", %{
    tmp_dir: dir
  } do
    files =
      native(%{
        "skills/old-name/SKILL.md" => document("projected", "metadata:\n  tags: [demo]\n"),
        "skills/old-name/data/example.txt" => "data"
      })

    assert {:ok, normalized} = Package.normalize(files)
    assert {:ok, expected} = PluginProtocol.load(normalized)

    Enum.each(normalized, fn {path, bytes} ->
      destination = Elixir.Path.join(dir, path)
      File.mkdir_p!(Elixir.Path.dirname(destination))
      File.write!(destination, bytes)
    end)

    assert {:ok, actual} = PluginProtocol.load_directory(dir)
    assert actual.skills == expected.skills
    assert actual.diagnostics == expected.diagnostics
    assert actual.files == expected.files
  end

  test "unchanged portable-compatible native skills need no projection index" do
    files = %{"skills/sample/SKILL.md" => document("sample")}

    assert {:ok, ^files, %{}, nil} =
             NativeSkills.normalize(files, %{}, %{
               "skills/sample/SKILL.md" => "skills/sample/SKILL.md"
             })

    assert Projection.backup_path("skills/sample/SKILL.md") ==
             ".backplane/native/skills/sample/SKILL.md"
  end

  defp native(files, manifest \\ %{}) do
    Map.put(
      files,
      ".codex-plugin/plugin.json",
      Formata.JSON.encode!(Map.merge(%{"name" => "sample-plugin"}, manifest))
    )
  end

  defp portable_manifest do
    Formata.JSON.encode!(%{
      "$schema" => PluginProtocol.Manifest.schema(),
      "name" => "sample-plugin"
    })
  end

  defp document(name, extra \\ "", body \\ "Body.\n", description \\ "Demo.") do
    "---\nname: " <> name <> "\ndescription: " <> description <> "\n" <> extra <> "---\n" <> body
  end
end
