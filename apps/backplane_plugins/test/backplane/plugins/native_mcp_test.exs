defmodule Backplane.Plugins.NativeMCPTest do
  use ExUnit.Case, async: true

  alias Backplane.PluginProtocol
  alias Backplane.Plugins.Package

  @moduletag :tmp_dir

  test "implicit and explicit stdio convert only the native root cwd and display fields" do
    raw = %{
      "command" => "node",
      "args" => ["./mcp/server.mjs"],
      "cwd" => ".",
      "description" => "Local widgets",
      "title" => "Data Analytics",
      "icons" => [%{"src" => "./assets/icon.svg", "mimeType" => "image/svg+xml"}]
    }

    for server <- [raw, Map.put(raw, "type", "stdio")] do
      files = native(%{"demo" => server})
      assert {:ok, normalized} = Package.normalize(files)
      assert normalized[".mcp.json"] == files[".mcp.json"]

      assert {:ok, %{mcp_servers: %{"demo" => portable}, diagnostics: []}} =
               PluginProtocol.load(normalized)

      assert portable == %{
               "type" => "stdio",
               "cwd" => "${PLUGIN_ROOT}",
               "command" => "node",
               "args" => ["./mcp/server.mjs"]
             }
    end
  end

  test "remote display metadata leaves the endpoint and literal headers intact" do
    raw = %{
      "type" => "http",
      "url" => "https://example.test/mcp",
      "note" => "Operator guide",
      "headers" => %{"X-Version" => "v2"}
    }

    files = native(%{"remote" => raw})
    assert {:ok, normalized} = Package.normalize(files)
    assert normalized[".mcp.json"] == files[".mcp.json"]

    assert {:ok, %{mcp_servers: %{"remote" => portable}, diagnostics: []}} =
             PluginProtocol.load(normalized)

    assert portable == raw |> Map.delete("note") |> Map.put("type", "streamable-http")
  end

  test "the portable manifest supplies the exact per-server OAuth requirements for a host binding",
       %{tmp_dir: dir} do
    scopes = [
      "https://www.googleapis.com/auth/calendar",
      "https://www.googleapis.com/auth/calendar.readonly"
    ]

    resource = "https://resource.example.test"

    raw = %{
      "type" => "http",
      "url" => "https://calendar.example.test/mcp",
      "scopes" => scopes,
      "oauth_resource" => resource,
      "oauth" => %{
        "callback_port" => 12798,
        "client_id" => "<NATIVE_CLIENT_ID>",
        "client_secret" => "<NATIVE_CLIENT_SECRET>"
      }
    }

    files = native(%{"calendar" => raw, "plain" => %{"url" => "https://example.test/public"}})
    assert {:ok, normalized} = Package.normalize(files)
    assert normalized[".mcp.json"] == files[".mcp.json"]

    for path <- ["mcp.json", "plugin.json"] do
      refute normalized[path] =~ "NATIVE_CLIENT"
      refute normalized[path] =~ "callback_port"
    end

    assert {:ok, package} = PluginProtocol.load(normalized)
    assert package.diagnostics == []
    assert package.mcp_servers["calendar"] == %{"type" => "streamable-http", "url" => raw["url"]}

    assert package.manifest["extensions"]["org.gsmlg.backplane"]["mcpOAuth"] ==
             %{"calendar" => %{"oauth_resource" => resource, "scopes" => scopes}}

    Enum.each(normalized, fn {path, bytes} ->
      path = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bytes)
    end)

    assert {:ok, ^package} = PluginProtocol.load_directory(dir)
  end

  test "unknown native options and unrepresentable OAuth fail closed per component" do
    remote = %{"url" => "https://example.test/mcp"}

    entries = [
      {"unknown", Map.put(remote, "retry_policy", true), "retry_policy"},
      {"auth-option", Map.put(remote, "oauth", %{"unsupported_grant" => "sensitive-setting"}),
       "oauth"},
      {"invalid-scopes", Map.merge(remote, %{"oauth" => %{}, "scopes" => ["two scopes"]}),
       "scopes"},
      {"orphan-scopes", Map.put(remote, "scopes", ["read"]), "scopes"},
      {"invalid-resource", Map.put(remote, "oauth_resource", "custom://audience"),
       "oauth_resource"},
      {"conflicting-auth",
       Map.merge(remote, %{
         "headers" => %{"AUTHORIZATION" => "conflicting-native-token"},
         "oauth" => %{}
       }), "oauth"},
      {"cwd", %{"command" => "node", "cwd" => "../outside"}, "stdio"}
    ]

    servers = Map.new(entries, fn {name, spec, _field} -> {name, spec} end)
    assert {:ok, normalized} = Package.normalize(native(Map.put(servers, "good", remote)))
    assert {:ok, package} = PluginProtocol.load(normalized)
    assert Map.keys(package.mcp_servers) == ["good"]
    refute normalized["mcp.json"] =~ "sensitive-setting"
    refute normalized["mcp.json"] =~ "conflicting-native-token"
    refute Map.has_key?(package.manifest, "extensions")

    for {name, _spec, field} <- entries do
      diagnostic = Enum.find(package.diagnostics, &(&1.path == "mcp.json#/mcpServers/" <> name))
      assert diagnostic.code == :invalid_mcp_server
      assert diagnostic.message =~ field
    end
  end

  defp native(servers) do
    %{
      ".codex-plugin/plugin.json" => ~s({"name":"native-mcp"}),
      ".mcp.json" => Formata.JSON.encode!(%{"mcpServers" => servers}, pretty: true)
    }
  end
end
