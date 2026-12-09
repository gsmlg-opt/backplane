defmodule Backplane.Plugins.PackageTest do
  use BackplanePlugins.DataCase, async: false

  alias Backplane.PluginProtocol
  alias Backplane.PluginProtocol.Archive
  alias Backplane.Plugins
  alias Backplane.Plugins.Package

  test "Codex and Cursor imports preserve native files and discover portable skills and MCP" do
    for kind <- ["codex", "cursor"] do
      manifest =
        Formata.JSON.encode!(%{
          "name" => "native-" <> kind,
          "description" => "Native package",
          "skills" => "./skills",
          "mcpServers" => "./.mcp.json",
          "hooks" => %{"hooks" => %{"SessionStart" => []}}
        })

      native_mcp =
        Formata.JSON.encode!(%{
          "mcpServers" => %{
            "remote" => %{"type" => "http", "url" => "https://mcp.example/mcp"},
            "local" => %{"command" => "echo", "args" => ["hello"]}
          }
        })

      native_files = %{
        ("." <> kind <> "-plugin/plugin.json") => manifest,
        ".mcp.json" => native_mcp,
        "skills/example/SKILL.md" =>
          "---\nname: example\ndescription: Native skill\n---\n\nUse the native plugin.",
        "skills/example/scripts/run.sh" => "echo example",
        "assets/data.bin" => <<0, 7, 8>>
      }

      assert {:ok, release} = Plugins.import_files(native_files)
      assert {:ok, files} = Archive.unpack(release.artifact)
      assert Map.take(files, Map.keys(native_files)) == native_files
      assert {:ok, package} = PluginProtocol.load(files)
      assert package.manifest["name"] == "native-" <> kind
      assert [%{name: "example"}] = package.skills
      assert package.mcp_servers["remote"]["type"] == "streamable-http"
      assert package.mcp_servers["local"]["type"] == "stdio"
      assert package.diagnostics == []
    end
  end

  test "a Codex marketplace root with a Claude manifest imports all declared skills and their resources" do
    manifest = %{
      "name" => "ui-ux-pro-max",
      "version" => "2.15.0",
      "skills" => "./.claude/skills/"
    }

    index = %{
      name: "market",
      plugins: [%{name: "ui-ux-pro-max", source: %{source: "local", path: "./"}}]
    }

    script = ".claude/skills/ui-ux-pro-max/scripts/search.py"

    files = %{
      ".agents/plugins/marketplace.json" => Formata.JSON.encode!(index),
      ".claude-plugin/plugin.json" => Formata.JSON.encode!(manifest),
      ".claude/skills/ui-ux-pro-max/SKILL.md" =>
        "---\nname: ui-ux-pro-max\ndescription: UI design\n---\nSearch with scripts/search.py.",
      script => "print('search')",
      ".claude/skills/ui-ux-pro-max/data/styles.csv" => "id,name\n1,example",
      ".claude/skills/brand/SKILL.md" =>
        "---\nname: brand\ndescription: Brand design\n---\nBrand.",
      "cli/assets/internal/SKILL.md" => "not a declared skill"
    }

    assert {:ok, release} = Plugins.import_files(files, %{file_modes: %{script => 0o755}})

    assert {:ok, %{files: archived, modes: modes}} =
             Archive.unpack_with_metadata(release.artifact)

    assert Map.take(archived, Map.keys(files)) == files
    assert modes[script] == 0o755
    assert modes["skills/ui-ux-pro-max/scripts/search.py"] == 0o755
    assert {:ok, package} = PluginProtocol.load(archived)
    assert package.diagnostics == []
    assert package.manifest["name"] == "ui-ux-pro-max"
    assert package.manifest["version"] == "2.15.0"
    assert [%{name: "brand"}, %{name: "ui-ux-pro-max"} = skill] = package.skills
    assert skill.files["skills/ui-ux-pro-max/scripts/search.py"] == files[script]

    assert skill.files["skills/ui-ux-pro-max/data/styles.csv"] ==
             files[".claude/skills/ui-ux-pro-max/data/styles.csv"]

    assert {:ok, ^archived, ^modes} = Package.normalize(archived, modes)
  end

  test "Claude compatibility preserves native manifest priority and rejects unsafe or overlapping skill files" do
    path = ".claude-plugin/plugin.json"

    files = %{
      path => Formata.JSON.encode!(%{"name" => "claude", "skills" => "./.claude/skills/"})
    }

    for kind <- ["codex", "cursor"] do
      mixed =
        Map.put(
          files,
          "." <> kind <> "-plugin/plugin.json",
          Formata.JSON.encode!(%{"name" => kind})
        )

      assert {:ok, normalized} = Package.normalize(mixed)
      assert %{"name" => ^kind} = Formata.JSON.decode!(normalized["plugin.json"])
    end

    assert {:error, :missing_native_skill_path} = Package.normalize(files)

    for root <- ["../outside", "/.claude/skills", "./.claude/../outside"] do
      assert {:error, :unsafe_native_skill_path} =
               Package.normalize(%{
                 path => Formata.JSON.encode!(%{"name" => "claude", "skills" => root})
               })
    end

    source = Map.put(files, ".claude/skills/design/SKILL.md", "native")

    assert {:error, :native_skill_path_collision} =
             Package.normalize(Map.put(source, "skills/design/SKILL.md", "existing"))

    assert {:error, :file_directory_conflict} =
             Package.normalize(Map.put(source, "skills/design", "existing"))

    assert {:error, :invalid_native_manifest} = Package.normalize(%{path => "[]"})
  end

  test "Codex and Claude skill declarations accept a collection and an individual skill directory" do
    for native <- [".codex-plugin/plugin.json", ".claude-plugin/plugin.json"] do
      manifest = %{
        "name" => "bundle",
        "skills" => ["./library/", "./extras/clock", "./library/paint", "./skills/"]
      }

      script = "extras/clock/scripts/run"

      skills = [
        {"library/paint/SKILL.md", "paint"},
        {"library/brush/SKILL.md", "brush"},
        {"extras/clock/SKILL.md", "clock"},
        {"skills/default/SKILL.md", "default"}
      ]

      files =
        Map.new(skills, fn {src, name} ->
          {src, "---\nname: #{name}\ndescription: Example skill\n---\nRun #{name}."}
        end)

      files =
        Map.merge(files, %{
          native => Formata.JSON.encode!(manifest),
          script => "echo clock",
          "library/README" => "collection"
        })

      assert {:ok, archived, modes} = Package.normalize(files, %{script => 0o755})
      assert Map.take(archived, Map.keys(files)) == files
      assert {:ok, package} = PluginProtocol.load(archived)
      assert [] == package.diagnostics
      assert Enum.map(package.skills, & &1.name) == ~w(brush clock default paint)
      assert archived["skills/clock/scripts/run"] == "echo clock"
      assert modes["skills/clock/scripts/run"] == 0o755
      refute Map.has_key?(archived, "skills/README")
    end
  end

  test "a native skill declaration cannot overwrite a second skill with the same name" do
    manifest = %{"name" => "bundle", "skills" => ["./a", "./b"]}

    files = %{
      ".codex-plugin/plugin.json" => Formata.JSON.encode!(manifest),
      "a/paint/SKILL.md" => "first",
      "b/paint/SKILL.md" => "second"
    }

    assert {:error, :native_skill_path_collision} = Package.normalize(files)
  end

  test "native packages reject unsafe declarations" do
    path = ".codex-plugin/plugin.json"
    manifest = %{"name" => "native"}

    assert {:error, :unsafe_native_mcp_path} =
             Plugins.import_files(%{
               path => Formata.JSON.encode!(Map.put(manifest, "mcpServers", "../private.json"))
             })

    assert {:error, :missing_native_mcp_config} =
             Plugins.import_files(%{
               path => Formata.JSON.encode!(Map.put(manifest, "mcpServers", "./missing.json"))
             })

    assert {:error, :missing_native_skill_path} =
             Plugins.import_files(%{
               path => Formata.JSON.encode!(Map.put(manifest, "skills", "./commands"))
             })
  end

  test "imports select the first Agent Plugin, Codex, Cursor, or Claude Code manifest" do
    manifests = [
      {"plugin.json", "Agent Plugin"},
      {".codex-plugin/plugin.json", "Codex"},
      {".cursor-plugin/plugin.json", "Cursor"},
      {".claude-plugin/plugin.json", "Claude Code"}
    ]

    for index <- 0..3 do
      selected = Enum.drop(manifests, index)
      [{_path, description} | _] = selected

      files =
        Map.new(selected, fn {path, description} ->
          {path,
           Formata.JSON.encode!(%{
             "$schema" => Backplane.PluginProtocol.Manifest.schema(),
             "name" => "manifest-priority-#{index}",
             "description" => description
           })}
        end)

      assert {:ok, release} = Plugins.import_files(files)
      assert release.manifest["description"] == description
      assert {:ok, archived} = Archive.unpack(release.artifact)
      assert Map.take(archived, Map.keys(files)) == files
    end
  end

  test "the selected native manifest supplies component declarations" do
    codex = %{
      "name" => "component-priority",
      "skills" => "./library/selected",
      "mcpServers" => %{
        "selected" => %{"url" => "https://selected.example/mcp"}
      }
    }

    lower_priority = %{
      "name" => "ignored",
      "skills" => "./missing",
      "mcpServers" => "./missing.json"
    }

    files = %{
      ".codex-plugin/plugin.json" => Formata.JSON.encode!(codex),
      ".cursor-plugin/plugin.json" => Formata.JSON.encode!(lower_priority),
      ".claude-plugin/plugin.json" => Formata.JSON.encode!(lower_priority),
      "library/selected/SKILL.md" =>
        "---\nname: selected\ndescription: Selected skill\n---\nSelected."
    }

    assert {:ok, release} = Plugins.import_files(files)
    assert {:ok, archived} = Archive.unpack(release.artifact)
    assert {:ok, package} = PluginProtocol.load(archived)
    assert [%{name: "selected"}] = package.skills
    assert Map.keys(package.mcp_servers) == ["selected"]
    assert package.mcp_servers["selected"]["url"] == "https://selected.example/mcp"
    assert package.diagnostics == []
  end

  test "native skill-only package and existing portable packages keep original files" do
    files = %{
      ".codex-plugin/plugin.json" => Formata.JSON.encode!(%{"name" => "skill-only"})
    }

    assert {:ok, release} = Plugins.import_files(files)
    assert {:ok, package_files} = Archive.unpack(release.artifact)
    assert package_files[".codex-plugin/plugin.json"] == files[".codex-plugin/plugin.json"]
    assert {:ok, package} = PluginProtocol.load(package_files)
    assert package.mcp_servers == %{}
    assert package.diagnostics == []
    assert {:ok, ^package_files} = Backplane.Plugins.Package.normalize(package_files)
  end

  test "official native skill directory forms include trailing slashes" do
    for selection <- ["skills/", "./skills/", ["skills/"], ["./skills/"]] do
      files = %{
        ".cursor-plugin/plugin.json" =>
          Formata.JSON.encode!(%{"name" => "official-skills", "skills" => selection}),
        "skills/example/SKILL.md" =>
          "---\nname: example\ndescription: An example\n---\n\nExample."
      }

      assert {:ok, normalized} = Package.normalize(files)
      assert {:ok, package} = PluginProtocol.load(normalized)
      assert [%{name: "example"}] = package.skills
      assert Map.take(normalized, Map.keys(files)) == files
    end
  end

  test "native remote OAuth metadata remains in its original file while portable auth is client owned" do
    servers = %{
      "figma" => %{
        "type" => "http",
        "url" => "https://mcp.figma.com/mcp",
        "oauth_resource" => "https://mcp.figma.com/mcp"
      },
      "other" => %{
        "type" => "http",
        "url" => "https://mcp.example/mcp",
        "oauth" => %{"client_id" => "public-example"},
        "headers" => %{"X-Client" => "example"}
      },
      "unsupported" => %{
        "type" => "http",
        "url" => "https://mcp.example/unsupported",
        "unrecognized_option" => true
      }
    }

    files = %{
      ".codex-plugin/plugin.json" => Formata.JSON.encode!(%{"name" => "native-auth"}),
      ".mcp.json" => Formata.JSON.encode!(%{"mcpServers" => servers}, pretty: true)
    }

    assert {:ok, normalized} = Package.normalize(files)
    assert normalized[".mcp.json"] == files[".mcp.json"]
    assert {:ok, package} = PluginProtocol.load(normalized)

    assert package.mcp_servers["figma"] == %{
             "type" => "streamable-http",
             "url" => "https://mcp.figma.com/mcp"
           }

    assert package.mcp_servers["other"]["headers"] == %{"X-Client" => "example"}
    refute Map.has_key?(package.mcp_servers["other"], "oauth")
    refute Map.has_key?(package.mcp_servers, "unsupported")
    assert Enum.any?(package.diagnostics, &(&1.code == :invalid_mcp_server))
  end

  test "Cursor root MCP declarations preserve original bytes with collision checks" do
    original =
      ~s({"mcpServers":{"playwright":{"command":"npx","args":["-y","@playwright/mcp@latest"]}}}\n)

    files = %{
      ".cursor-plugin/plugin.json" =>
        Formata.JSON.encode!(%{"name" => "playwright", "mcpServers" => "./mcp.json"}),
      "mcp.json" => original
    }

    assert {:ok, normalized} = Package.normalize(files)
    assert normalized[".backplane/native/mcp.json"] == original
    assert normalized[".cursor-plugin/plugin.json"] == files[".cursor-plugin/plugin.json"]
    assert {:ok, package} = PluginProtocol.load(normalized)

    assert package.mcp_servers["playwright"] == %{
             "type" => "stdio",
             "command" => "npx",
             "args" => ["-y", "@playwright/mcp@latest"]
           }

    assert package.diagnostics == []
    assert {:ok, ^normalized} = Package.normalize(normalized)

    assert {:error, :native_mcp_backup_collision} =
             Package.normalize(Map.put(files, ".backplane/native/mcp.json", "owned data"))

    assert {:error, :file_directory_conflict} =
             Package.normalize(Map.put(files, ".backplane", "owned data"))
  end

  test "native MCP normalization rejects unknown documents and keeps portable component diagnostics" do
    native = %{".cursor-plugin/plugin.json" => Formata.JSON.encode!(%{"name" => "formats"})}

    for config <- [
          %{"$schema" => "https://example.test/unsupported", "mcpServers" => %{}},
          %{"mcpServers" => %{}, "unknown" => true},
          %{"unknown" => true},
          []
        ] do
      assert {:error, :unsupported_native_mcp_config} =
               Package.normalize(Map.put(native, "mcp.json", Formata.JSON.encode!(config)))
    end

    portable = %{
      "$schema" => "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json",
      "mcpServers" => %{
        "valid" => %{"type" => "stdio", "command" => "example"},
        "invalid" => %{"type" => "unsupported"}
      }
    }

    files = Map.put(native, "mcp.json", Formata.JSON.encode!(portable, pretty: true))
    assert {:ok, normalized} = Package.normalize(files)
    assert normalized["mcp.json"] == files["mcp.json"]
    refute Map.has_key?(normalized, ".backplane/native/mcp.json")
    assert {:ok, package} = PluginProtocol.load(normalized)
    assert package.mcp_servers["valid"]
    assert Enum.any?(package.diagnostics, &(&1.code == :invalid_mcp_server))
  end
end
