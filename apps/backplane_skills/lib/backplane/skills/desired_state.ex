defmodule Backplane.Skills.DesiredState do
  @moduledoc """
  Builds the skill desired-state payload for authenticated host agents.
  """

  alias Backplane.Skills.{AgentManage, AgentMcpServer, AgentMcpServers, Host, HostSkillSelection}

  @doc "Return selected skill bundles and MCP server configs for a host agent."
  @spec for_host(Host.t()) :: {:ok, map()}
  def for_host(%Host{} = host) do
    skills = host |> HostSkillSelection.deployments() |> Enum.map(&desired_skill/1)

    servers = AgentMcpServers.list_enabled_for_host(host.id)
    {native_prefixes, selected_servers} = AgentMcpServers.selected_for_host(host, servers)

    {:ok,
     %{
       schema_version: 2,
       host: %{id: host.id, name: host.name},
       skills: skills,
       skill_directories: HostSkillSelection.settings(host)["directories"],
       report_skill_inventory: true,
       skill_inventory_limit: AgentManage.skill_inventory_limit(),
       mcp_tool_name_compatibility: Backplane.Registry.ToolRegistry.tool_name_compatibility?(),
       mcp_servers: Enum.map(selected_servers, &desired_mcp_server/1),
       native_mcp_prefixes: native_prefixes
     }}
  end

  defp desired_skill(skill) do
    skill
    |> Map.delete(:blob_ref)
    |> Map.merge(%{enabled: true, bundle: %{transport: "websocket", event: "get_skill_bundle"}})
  end

  defp desired_mcp_server(%AgentMcpServer{} = server) do
    base = %{
      id: server.id,
      name: server.name,
      prefix: server.prefix,
      transport: server.transport,
      enabled: server.enabled
    }

    case server.transport do
      "http" ->
        Map.put(base, :url, server.url)

      "stdio" ->
        base
        |> Map.put(:command, server.command)
        |> Map.put(:args, server.args || [])
        |> Map.put(:env, server.env || %{})

      _ ->
        base
    end
  end
end
