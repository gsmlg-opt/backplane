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

  test "native packages reject unsafe declarations and ambiguous manifests" do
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

    assert {:error, :unsupported_native_skill_paths} =
             Plugins.import_files(%{
               path => Formata.JSON.encode!(Map.put(manifest, "skills", "./commands"))
             })

    assert {:error, :ambiguous_native_manifest} =
             Plugins.import_files(%{
               path => Formata.JSON.encode!(manifest),
               ".cursor-plugin/plugin.json" => Formata.JSON.encode!(manifest)
             })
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
