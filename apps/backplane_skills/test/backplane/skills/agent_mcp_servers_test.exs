defmodule Backplane.Skills.AgentMcpServersTest do
  use BackplaneSkills.DataCase

  alias Backplane.Skills.{AgentMcpServers, DesiredState, Hosts}

  @attrs %{name: "Docs", prefix: "docs", url: "https://example.com/mcp"}

  setup do
    {:ok, a} = Hosts.create_agent(%{name: "first"})
    {:ok, b} = Hosts.create_agent(%{name: "second"})
    {:ok, c} = Hosts.create_agent(%{name: "third"})
    %{a: a, b: b, c: c}
  end

  test "one server is selectable only on its assigned hosts and keeps its ID on reassignment", %{
    a: a,
    b: b,
    c: c
  } do
    {:ok, server} = AgentMcpServers.create(Map.put(@attrs, :host_ids, [a.id, b.id]))
    id = server.id
    assert Enum.sort([a.id, b.id]) == AgentMcpServers.get!(id).host_ids
    refute AgentMcpServers.get!(id).global
    {:ok, a} = AgentMcpServers.select_for_host(a, [id])
    {:ok, b} = AgentMcpServers.select_for_host(b, [id])
    assert {:error, :invalid_mcp_selection} = AgentMcpServers.select_for_host(c, [id])
    assert {:ok, %{mcp_servers: [%{id: ^id}]}} = DesiredState.for_host(a)
    assert {:ok, %{mcp_servers: [%{id: ^id}]}} = DesiredState.for_host(b)
    assert {:ok, %{mcp_servers: []}} = DesiredState.for_host(c)
    assert {:ok, %{id: ^id}} = AgentMcpServers.update(server, %{"host_ids" => [b.id, c.id]})
    assert {:ok, %{mcp_servers: []}} = DesiredState.for_host(a)
    assert {:ok, %{mcp_servers: [%{id: ^id}]}} = DesiredState.for_host(b)
    {:ok, _} = AgentMcpServers.select_for_host(c, [id])
    assert {:ok, %{global: true, host_ids: []}} = AgentMcpServers.update(server, %{global: true})
    assert {:ok, %{mcp_servers: [%{id: ^id}]}} = DesiredState.for_host(a)
  end

  test "new restricted servers require a selection" do
    assert {:error, changeset} = AgentMcpServers.create(Map.put(@attrs, :host_ids, []))
    assert changeset.errors[:host_ids]
    assert [] == AgentMcpServers.list()
  end

  test "overlapping prefixes and unknown or empty selections roll back", %{a: a, b: b, c: c} do
    {:ok, _} = AgentMcpServers.create(Map.put(@attrs, :host_id, a.id))
    {:ok, server} = AgentMcpServers.create(Map.put(@attrs, :host_id, b.id))

    for ids <- [[c.id, a.id], [c.id, Ecto.UUID.generate()], []] do
      assert {:error, changeset} =
               AgentMcpServers.update(server, %{name: "Updated", host_ids: ids})

      assert changeset.errors[:host_ids]
      assert AgentMcpServers.get!(server.id).host_ids == [b.id]
      assert AgentMcpServers.get!(server.id).name == "Docs"
    end
  end

  test "deleting the last assigned host cannot make a server global", %{a: a, b: b} do
    {:ok, server} = AgentMcpServers.create(Map.put(@attrs, :host_ids, [a.id]))
    Repo.delete!(a)
    assert %{global: false, host_ids: []} = AgentMcpServers.get!(server.id)
    assert [] == AgentMcpServers.list_for_host(b.id)
  end
end
