defmodule Backplane.Plugins.MarketplaceSnapshotTest do
  use ExUnit.Case, async: true

  alias Backplane.PluginProtocol.Manifest
  alias Backplane.Plugins.MarketplaceSnapshot

  test "one portable package supplies all clients with executable resources and native MCP settings" do
    servers = %{
      "remote" => %{
        "type" => "streamable-http",
        "url" => "https://example.test/mcp",
        "headers" => %{"X-Mode" => "reports"}
      },
      "local" => %{
        "type" => "stdio",
        "command" => "./bin/run",
        "args" => ["${PLUGIN_ROOT}/skills/test/data"],
        "env" => %{"BASE" => "${PLUGIN_ROOT}"}
      }
    }

    portable =
      json(%{
        "mcpServers" => servers,
        "$schema" => "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json"
      })

    package = %{"mcp.json" => portable, "bin/run" => "run", "skills/test/SKILL.md" => "skill"}
    assert {:ok, files, modes} = snapshot(package)
    assert files["plugins/p/mcp.json"] == portable
    assert modes["plugins/p/bin/run"] == 0o755

    for client <- ~w(cursor codex claude) do
      manifest = files["plugins/p/.#{client}-plugin/plugin.json"] |> Formata.JSON.decode!()
      assert manifest["name"] == "demo"

      config =
        case manifest["mcpServers"] do
          servers when is_map(servers) ->
            %{"mcpServers" => servers}

          ref ->
            files["plugins/p/" <> String.trim_leading(ref || ".mcp.json", "./")]
            |> Formata.JSON.decode!()
        end

      assert config["mcpServers"]["remote"] == %{servers["remote"] | "type" => "http"}

      plugin_root =
        %{
          "cursor" => "${CURSOR_PLUGIN_ROOT}",
          "codex" => "${PLUGIN_ROOT}",
          "claude" => "${CLAUDE_PLUGIN_ROOT}"
        }[client]

      assert config["mcpServers"]["local"]["command"] == plugin_root <> "/bin/run"
      assert config["mcpServers"]["local"]["args"] == [plugin_root <> "/skills/test/data"]
      assert config["mcpServers"]["local"]["env"] == %{"BASE" => plugin_root}
    end

    grok_mcp = files["native/grok/p/.mcp.json"] |> Formata.JSON.decode!()
    assert grok_mcp["mcpServers"]["local"]["command"] == "${GROK_PLUGIN_ROOT}/bin/run"
    assert grok_mcp["mcpServers"]["remote"]["type"] == "http"

    agy_manifest = files["plugins/p/.antigravity-plugin/plugin.json"] |> Formata.JSON.decode!()
    assert agy_manifest["name"] == "demo"
    agy_mcp = files["plugins/p/mcp_config.json"] |> Formata.JSON.decode!()
    assert agy_mcp["mcpServers"]["local"]["command"] == "${PLUGIN_ROOT}/bin/run"
    refute Map.has_key?(agy_mcp["mcpServers"]["local"], "type")
    assert agy_mcp["mcpServers"]["remote"]["serverUrl"] == "https://example.test/mcp"

    for client <- ~w(sigma synapsis) do
      manifest = files["plugins/p/.#{client}-plugin/plugin.json"] |> Formata.JSON.decode!()
      assert manifest["name"] == "demo"
      refute Map.has_key?(manifest, "mcpServers")
    end

    assert Formata.JSON.decode!(files[".grok-plugin/marketplace.json"])["plugins"] == [
             %{
               "name" => "demo",
               "source" => %{"type" => "local", "path" => "./native/grok/p"}
             }
           ]
  end

  test "generated Cursor metadata uses the allowed contact fields and valid optional URIs" do
    for {author, expected} <- [
          {%{"name" => "Team", "email" => "team@example.com", "url" => "https://example.com"},
           %{"name" => "Team", "email" => "team@example.com"}},
          {%{"name" => "Team", "email" => "invalid"}, %{"name" => "Team"}},
          {%{"name" => "", "email" => "team@example.com"}, nil},
          {%{"url" => "https://example.com"}, nil}
        ] do
      manifest =
        json(%{
          "$schema" => Manifest.schema(),
          "name" => "demo",
          "author" => author,
          "homepage" => "private docs",
          "repository" => "https://example.com/demo.git"
        })

      assert {:ok, files, _} = snapshot(%{"plugin.json" => manifest})
      cursor = Formata.JSON.decode!(files["plugins/p/.cursor-plugin/plugin.json"])
      assert cursor["author"] == expected
      refute Map.has_key?(cursor, "homepage")
      assert cursor["repository"] == "https://example.com/demo.git"
      assert files["plugins/p/plugin.json"] == manifest
    end
  end

  test "authored files at a prospective Codex config path survive alongside the compatibility manifest" do
    package = %{
      ".codex-plugin/mcp.json" => "original bytes",
      "mcp.json" =>
        json(%{"mcpServers" => %{"local" => %{"type" => "stdio", "command" => "test"}}})
    }

    assert {:ok, files, _} = snapshot(package)
    assert files["plugins/p/.codex-plugin/mcp.json"] == "original bytes"
    manifest = Formata.JSON.decode!(files["plugins/p/.codex-plugin/plugin.json"])
    assert %{"local" => %{"command" => "test"}} = manifest["mcpServers"]
  end

  test "restores the original Cursor root config without modifying the portable package or original manifest" do
    original =
      ~s({"mcpServers":{"docs":{"type":"http","url":"https://example.test/mcp","oauth":{"audience":"plugin"}}}})

    native_manifest =
      ~s({"name":"demo","displayName":"Original Cursor Plugin","mcpServers":"./mcp.json"})

    portable =
      ~s({"mcpServers":{"docs":{"type":"streamable-http","url":"https://example.test/mcp"}}})

    package = %{
      "mcp.json" => portable,
      ".backplane/native/mcp.json" => original,
      ".cursor-plugin/plugin.json" => native_manifest,
      "bin/run" => "run"
    }

    assert {:ok, files, modes} = snapshot(package)

    assert [%{"source" => cursor_path}] =
             Formata.JSON.decode!(files[".cursor-plugin/marketplace.json"])["plugins"]

    refute cursor_path == "plugins/p"
    assert files[cursor_path <> "/.cursor-plugin/plugin.json"] == native_manifest
    assert files[cursor_path <> "/mcp.json"] == original
    assert files[cursor_path <> "/bin/run"] == "run"
    assert modes[cursor_path <> "/bin/run"] == 0o755
    assert files["plugins/p/mcp.json"] == portable
    assert files["plugins/p/.backplane/native/mcp.json"] == original
  end

  test "malformed portable or authored documents return bounded errors" do
    for file <- [
          "plugin.json",
          "mcp.json",
          ".cursor-plugin/plugin.json",
          ".codex-plugin/plugin.json"
        ],
        bytes <- ["{", "[1]", :binary.copy("x", 1_048_577)] do
      assert {:error, :invalid_marketplace_json} = snapshot(%{file => bytes})
    end

    assert {:error, :marketplace_too_large} = snapshot(%{}, max_files: 4)
    assert {:error, :marketplace_too_large} = snapshot(%{}, max_total_bytes: 200)
    assert {:error, :file_directory_conflict} = snapshot(%{".cursor-plugin" => "authored"})
  end

  test "stdio data variables and SSE settings are projected per client without changing portable discovery" do
    config =
      json(%{
        "mcpServers" => %{
          "files" => %{
            "type" => "stdio",
            "command" => "./bin/run",
            "cwd" => "./dir",
            "args" => ["${PLUGIN_DATA}/db"]
          },
          "events" => %{
            "type" => "sse",
            "url" => "https://example.test/events",
            "headers" => %{"X-Mode" => "test"}
          }
        }
      })

    assert {:ok, files, modes} = snapshot(%{"bin/run" => "run", "mcp.json" => config})

    for {base, client, path} <- [
          {"plugins/p", "codex", ".codex-plugin/plugin.json"},
          {"plugins/p", "cursor", ".cursor-plugin/mcp.json"},
          {"plugins/p", "claude", ".mcp.json"},
          {"native/grok/p", "grok", ".mcp.json"},
          {"plugins/p", "agy", "mcp_config.json"}
        ] do
      servers = Formata.JSON.decode!(files[base <> "/" <> path])["mcpServers"]
      root = if client in ~w(cursor claude grok), do: String.upcase(client) <> "_", else: ""
      data = if client in ~w(claude grok), do: String.upcase(client) <> "_", else: ""
      assert servers["files"]["cwd"] == "${" <> root <> "PLUGIN_ROOT}/dir"
      assert servers["files"]["args"] == ["${" <> data <> "PLUGIN_DATA}/db"]
      assert servers["events"]["headers"] == %{"X-Mode" => "test"}

      if client == "agy" do
        assert servers["events"]["serverUrl"] == "https://example.test/events"
      else
        assert servers["events"]["type"] == "sse"
      end

      assert files[base <> "/mcp.json"] == config
      assert modes[base <> "/bin/run"] == 0o755
    end
  end

  test "an authored Codex manifest gets its own original configuration alongside the portable tree" do
    original = ~s({"mcpServers":{"demo":{"command":"run"}}})
    manifest = ~s({"name":"demo","mcpServers":"./mcp.json"})
    portable = ~s({"mcpServers":{}})

    package = %{
      "mcp.json" => portable,
      ".backplane/native/mcp.json" => original,
      ".codex-plugin/plugin.json" => manifest,
      "bin/run" => "ok"
    }

    assert {:ok, files, modes} = snapshot(package)

    [%{"source" => %{"path" => "./" <> base}}] =
      Formata.JSON.decode!(files[".agents/plugins/marketplace.json"])["plugins"]

    assert files[base <> "/.codex-plugin/plugin.json"] == manifest
    assert files[base <> "/mcp.json"] == original
    assert modes[base <> "/bin/run"] == 0o755
    assert files["plugins/p/mcp.json"] == portable
  end

  defp snapshot(package, limits \\ []) do
    package =
      Map.put_new(
        package,
        "plugin.json",
        json(%{"$schema" => Manifest.schema(), "name" => "demo"})
      )

    files = Map.new(package, fn {path, bytes} -> {"plugins/p/" <> path, bytes} end)

    modes =
      Map.new(package, fn {path, _} -> {path, if(path == "bin/run", do: 0o755, else: 0o644)} end)

    MarketplaceSnapshot.native(
      files,
      [%{path: "plugins/p", plugin_id: "p", file_modes: modes}],
      "market",
      limits
    )
  end

  defp json(value), do: Formata.JSON.encode!(value)
end
