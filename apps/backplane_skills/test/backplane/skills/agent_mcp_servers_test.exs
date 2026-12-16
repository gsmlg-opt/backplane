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

  test "an unassigned restricted server can be toggled without broadening its scope", %{
    a: a,
    b: b
  } do
    {:ok, server} = AgentMcpServers.create(Map.put(@attrs, :host_ids, [a.id]))
    Repo.delete!(a)
    orphan = AgentMcpServers.get!(server.id)

    assert {:ok, %{global: false, host_ids: [], enabled: false} = disabled} =
             AgentMcpServers.update(orphan, %{enabled: false})

    assert {:ok, %{global: false, host_ids: [], enabled: true}} =
             AgentMcpServers.update(disabled, %{enabled: true})

    assert [] == AgentMcpServers.list_for_host(b.id)

    for attrs <- [%{host_ids: []}, %{host_ids: [], enabled: false}] do
      assert {:error, changeset} = AgentMcpServers.update(orphan, attrs)
      assert changeset.errors[:host_ids]
    end
  end

  test "catalog changes reload selected hosts in both the previous and new scopes", %{
    a: a,
    b: b,
    c: c
  } do
    {:ok, server} = AgentMcpServers.create(Map.put(@attrs, :host_ids, [a.id, b.id]))
    {:ok, a} = AgentMcpServers.select_for_host(a, [server.id])
    {:ok, b} = AgentMcpServers.select_for_host(b, [server.id])
    watch_reloads([a, b, c])

    assert {:ok, updated} = AgentMcpServers.update(server, %{url: "https://changed.test/mcp"})
    assert_reloads([a, b])
    refute_receive {:reload, _}

    assert {:ok, reassigned} = AgentMcpServers.update(updated, %{host_ids: [b.id, c.id]})
    assert_reloads([a, b])
    refute_receive {:reload, _}

    assert {:ok, c} = AgentMcpServers.select_for_host(c, [server.id])
    assert {:ok, global} = AgentMcpServers.update(reassigned, %{global: true})
    assert_reloads([a, b, c])

    assert {:ok, disabled} = AgentMcpServers.update(global, %{enabled: false})
    assert_reloads([a, b, c])
    assert {:ok, _} = AgentMcpServers.delete(disabled)
    assert_reloads([a, b, c])
    refute_receive {:reload, _}
    assert Repo.reload!(a).mcp_selection == [server.id]
    assert Repo.reload!(b).mcp_selection == [server.id]
    assert Repo.reload!(c).mcp_selection == [server.id]
  end

  test "failed catalog changes do not request a host reload", %{a: a, b: b} do
    {:ok, server} = AgentMcpServers.create(Map.put(@attrs, :host_ids, [a.id]))
    {:ok, other} = AgentMcpServers.create(Map.put(@attrs, :host_ids, [b.id]))
    {:ok, a} = AgentMcpServers.select_for_host(a, [server.id])
    watch_reloads([a, b])

    assert {:error, _} = AgentMcpServers.update(server, %{url: "invalid"})
    assert {:error, _} = AgentMcpServers.update(server, %{host_ids: [b.id]})
    assert AgentMcpServers.get!(server.id).host_ids == [a.id]
    assert AgentMcpServers.get!(other.id).host_ids == [b.id]
    refute_receive {:reload, _}
  end

  test "built-in toggles reload inherited and explicit selections and retain opt-outs", %{
    a: a,
    b: b,
    c: c
  } do
    key = "host_agent.mcp.day.enabled"
    previous = :ets.lookup(:backplane_settings, key)

    on_exit(fn ->
      :ets.delete(:backplane_settings, key)
      :ets.insert(:backplane_settings, previous)
    end)

    {:ok, b} = AgentMcpServers.select_for_host(b, ["builtin:day"])
    {:ok, c} = AgentMcpServers.select_for_host(c, [])
    watch_reloads([a, b, c])

    for enabled <- [false, true] do
      assert :ok = AgentMcpServers.set_builtin_enabled("day", enabled)
      assert_reloads([a, b])
      refute_receive {:reload, _}
      assert {:ok, %{native_mcp_prefixes: prefixes}} = DesiredState.for_host(c)
      refute "day" in prefixes
    end

    assert {:error, :unknown_service} = AgentMcpServers.set_builtin_enabled("unknown", true)
    refute_receive {:reload, _}
    assert Repo.reload!(a).mcp_selection == nil
    assert Repo.reload!(b).mcp_selection == ["builtin:day"]
    assert Repo.reload!(c).mcp_selection == []
  end

  defp watch_reloads(hosts) do
    parent = self()

    for host <- hosts do
      pid =
        spawn_link(fn ->
          AgentMcpServers.subscribe_reload(host.id)
          send(parent, {:watching, host.id})
          forward_reloads(parent, host.id)
        end)

      on_exit(fn -> Process.exit(pid, :kill) end)
      assert_receive {:watching, id} when id == host.id
    end
  end

  defp forward_reloads(parent, host_id) do
    receive do
      :reload_mcp ->
        send(parent, {:reload, host_id})
        forward_reloads(parent, host_id)
    end
  end

  defp assert_reloads(hosts) do
    for %{id: id} <- hosts do
      assert_receive {:reload, ^id}
    end
  end
end
