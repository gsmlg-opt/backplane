defmodule Backplane.Admin.PluginContentsTest do
  use ExUnit.Case, async: true

  alias Backplane.Admin.PluginContents
  alias Backplane.PluginProtocol.{Archive, Manifest}

  test "inventories native documents and declarations from the package without exposing configuration" do
    files = %{
      "plugin.json" =>
        JSON.encode!(%{
          "$schema" => Manifest.schema(),
          "name" => "design",
          "extensions" => %{"com.example" => %{}}
        }),
      ".codex-plugin/plugin.json" =>
        JSON.encode!(%{
          "apps" => "./config/apps.json",
          "hooks" => [%{"hooks" => %{"SessionStart" => []}}, "./hooks/hooks.json"]
        }),
      "config/apps.json" => ~s({"apps":{"figma":{"id":"private-id"}}}),
      "hooks/hooks.json" => ~s({"hooks":{"PostToolUse":[{"command":"private-command"}]}}),
      "commands/design/review.md" => "# Review",
      "agents/design-review.md" =>
        "---\nname: Design Review\ndescription: Review the layout.\n---\n",
      "agents/openai.yaml" => "interface: {}",
      "rules/styles.mdc" => "# Styles",
      "skills/native/SKILL.md" =>
        "---\nname: Native Skill\ndescription: Native description.\nallowed-tools: [Read]\n---\n",
      "skills/no-metadata/SKILL.md" => "# Missing metadata",
      "skills/native/references/example/SKILL.md" => "# Nested example"
    }

    {:ok, bytes} = Archive.pack(files)
    assert {:ok, groups} = PluginContents.read(%{artifact: bytes})

    assert Map.new(groups) == %{
             "Skills" => [
               %{name: "Native Skill", detail: "Native description."},
               %{name: "no-metadata", detail: "skills/no-metadata/SKILL.md"}
             ],
             "Hooks" => [
               %{name: "PostToolUse", detail: nil},
               %{name: "SessionStart", detail: nil}
             ],
             "Agents" => [%{name: "Design Review", detail: "Review the layout."}],
             "Commands" => [%{name: "design/review", detail: "commands/design/review.md"}],
             "Rules" => [%{name: "styles", detail: "rules/styles.mdc"}],
             "Apps" => [%{name: "figma", detail: nil}],
             "Extensions" => [%{name: "com.example", detail: nil}]
           }
  end

  test "shows MCP invocation and endpoint details with credentials removed" do
    servers = %{
      "local" => %{
        "type" => "stdio",
        "command" => "npx",
        "args" => [
          "-y",
          "mcp-server",
          "--root",
          "./My Docs",
          "--token",
          "secret-one",
          "--api-key=secret-two"
        ],
        "env" => %{"TOKEN" => "secret-three"}
      },
      "stream" => %{
        "type" => "streamable-http",
        "url" =>
          "https://user:secret-four@mcp.example/tools?region=eu&api-key=secret-five&scope=read%20write",
        "headers" => %{"Authorization" => "secret-six"}
      },
      "events" => %{"type" => "sse", "url" => "https://mcp.example/events"},
      "plain" => %{"type" => "http", "url" => "http://localhost:4000/tools"}
    }

    assert mcp_items(servers) == %{
             "local" => %{
               name: "local",
               transport: "stdio",
               detail:
                 "npx -y mcp-server --root './My Docs' --token '[REDACTED]' '--api-key=[REDACTED]'"
             },
             "stream" => %{
               name: "stream",
               transport: "http",
               detail: "https://mcp.example/tools?region=eu&scope=read%20write"
             },
             "events" => %{
               name: "events",
               transport: "http",
               detail: "https://mcp.example/events"
             },
             "plain" => %{name: "plain", transport: "http", detail: "http://localhost:4000/tools"}
           }
  end

  test "malformed MCP declarations retain names without rendering arbitrary values" do
    servers = %{
      "url" => %{"type" => "http", "url" => "relative/path"},
      "args" => %{"type" => "stdio", "command" => "npx", "args" => [%{}]},
      "unknown" => %{"type" => "websocket", "url" => "wss://example.test"},
      "missing" => nil
    }

    assert mcp_items(servers) == %{
             "url" => %{name: "url", transport: "http", detail: nil},
             "args" => %{name: "args", transport: "stdio", detail: nil},
             "unknown" => %{name: "unknown", detail: nil},
             "missing" => %{name: "missing", detail: nil}
           }
  end

  defp mcp_items(servers) do
    {:ok, bytes} =
      Archive.pack(%{
        "plugin.json" => JSON.encode!(%{"$schema" => Manifest.schema(), "name" => "example"}),
        "mcp.json" => JSON.encode!(%{"mcpServers" => servers})
      })

    assert {:ok, [{"MCP servers", items}]} = PluginContents.read(%{artifact: bytes})
    Map.new(items, &{&1.name, &1})
  end
end
