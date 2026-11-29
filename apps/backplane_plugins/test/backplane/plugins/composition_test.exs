defmodule Backplane.Plugins.CompositionTest do
  use BackplanePlugins.DataCase, async: false

  alias Backplane.PluginProtocol
  alias Backplane.PluginProtocol.Archive
  alias Backplane.Plugins

  @manifest %{
    "$schema" => "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
    "name" => "hosted-services"
  }

  test "hosted MCP composition snapshots main and enabled named surfaces without credentials" do
    name = "plugins-" <> String.slice(Ecto.UUID.generate(), 0, 8)
    assert {:ok, _} = Backplane.Endpoints.create(%{name: name, mcp_enabled: true})

    assert {:ok, _} =
             Backplane.Endpoints.create(%{
               name: name <> "-off",
               enabled: false,
               mcp_enabled: true
             })

    assert {:ok, _} = Backplane.Endpoints.create(%{name: name <> "-llm", llm_enabled: true})

    assert {"Main MCP Hub", ""} in Plugins.mcp_options()
    assert {name, name} in Plugins.mcp_options()
    refute {name <> "-off", name <> "-off"} in Plugins.mcp_options()
    refute {name <> "-llm", name <> "-llm"} in Plugins.mcp_options()

    assert {:ok, release} =
             Plugins.compose_from_services(@manifest, [], ["", name, name], %{
               api_base_url: "https://backplane.example/gateway/",
               publisher: "team"
             })

    assert {:ok, files} = Archive.unpack(release.artifact)
    assert {:ok, package} = PluginProtocol.load(files)
    assert package.diagnostics == []

    assert package.mcp_servers == %{
             "backplane" => %{
               "type" => "streamable-http",
               "url" => "https://backplane.example/gateway/mcp"
             },
             ("backplane-" <> name) => %{
               "type" => "streamable-http",
               "url" => "https://backplane.example/gateway/endpoints/" <> name <> "/mcp"
             }
           }

    assert release.provenance["composition"] == %{
             "api_base_url" => "https://backplane.example/gateway",
             "mcp_endpoints" => ["", name]
           }
  end

  test "hosted composition validates the selected surfaces and public base URL" do
    assert {:error, :unavailable_mcp_endpoint} =
             Plugins.compose_from_services(@manifest, [], ["missing"], %{
               api_base_url: "https://backplane.example"
             })

    for base_url <- [
          nil,
          "https://token@backplane.example",
          "https://backplane.example?token=secret",
          "https://backplane.example#secret",
          "http://backplane.example"
        ] do
      assert {:error, :invalid_api_base_url} =
               Plugins.compose_from_services(@manifest, [], [""], %{api_base_url: base_url})
    end

    assert {:ok, local} =
             Plugins.compose_from_services(@manifest, [], [""], %{
               api_base_url: "http://localhost:4220"
             })

    assert {:ok, files} = Archive.unpack(local.artifact)

    assert Formata.JSON.decode!(files["mcp.json"])["mcpServers"]["backplane"]["url"] ==
             "http://localhost:4220/mcp"

    assert {:error, :invalid_service_selection} =
             Plugins.compose_from_services(@manifest, [], "", %{})
  end

  test "composition supports a plugin without MCP services or a public URL" do
    assert {:ok, release} = Plugins.compose_from_services(@manifest, [], [])
    assert {:ok, files} = Archive.unpack(release.artifact)
    assert {:ok, package} = PluginProtocol.load(files)
    assert package.mcp_servers == %{}
  end

  test "advanced MCP declarations merge with hosted selections and reject collisions" do
    custom = %{
      "$schema" => "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json",
      "mcpServers" => %{"custom" => %{"type" => "stdio", "command" => "echo"}}
    }

    assert {:ok, release} =
             Plugins.compose_from_services(@manifest, [], [""], %{
               api_base_url: "https://backplane.example",
               mcp: custom
             })

    assert {:ok, files} = Archive.unpack(release.artifact)
    assert {:ok, package} = PluginProtocol.load(files)
    assert Map.keys(package.mcp_servers) |> Enum.sort() == ["backplane", "custom"]

    collision = Map.put(custom, "mcpServers", %{"backplane" => custom["mcpServers"]["custom"]})

    assert {:error, :component_collision} =
             Plugins.compose_from_services(@manifest, [], [""], %{
               api_base_url: "https://backplane.example",
               mcp: collision
             })

    assert {:ok, custom_only} =
             Plugins.compose_from_services(@manifest, [], [], %{mcp: custom})

    assert custom_only.provenance["composition"]["api_base_url"] == nil

    assert {:error, :invalid_mcp_config} =
             Plugins.compose_from_services(@manifest, [], [], %{mcp: %{"invalid" => true}})
  end
end
