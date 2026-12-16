defmodule Backplane.Admin.HostAgentBulkSyncLiveTest do
  use Backplane.Admin.LiveCase

  alias Backplane.Skills.{AgentManage, Hosts}

  setup do
    AgentManage.clear()
    on_exit(fn -> AgentManage.clear() end)
  end

  test "Add remains available in the empty grid", %{conn: conn} do
    {:ok, view, _} = live(conn, "/system/host-agents")

    assert has_element?(
             view,
             "#host-agents-grid [data-grid-toolbar] #open-agent-modal[aria-label] svg"
           )

    assert has_element?(view, "#select-all-agents[disabled]")
    view |> element("#open-agent-modal") |> render_click()
    assert has_element?(view, "#host-agent-form")
  end

  test "only selected online agents with skill controls receive one sync and report separate outcomes",
       %{conn: conn} do
    {:ok, offline} = Hosts.create_agent(%{name: "offline"})
    old = connected("old", false)
    a = connected("alpha")
    b = connected("beta")
    c = connected("gamma")

    {:ok, view, _} = live(conn, "/system/host-agents")

    assert has_element?(
             view,
             "#host-agents-grid [data-grid-toolbar] #sync-selected-agents[disabled] svg"
           )

    for host <- [old, offline] do
      assert has_element?(view, "#select-agent-#{host.id}[disabled]")
      render_click(view, "select_agents", %{"id" => host.id})
    end

    assert has_element?(view, "#sync-selected-agents[disabled]")
    view |> element("#select-all-agents") |> render_click()
    assert has_element?(view, "#select-all-agents[checked]")
    view |> element("#select-agent-#{c.id}") |> render_click()
    assert has_element?(view, "#select-all-agents[aria-checked=mixed]")
    assert has_element?(view, ~s(#host-agents-grid[data-selected-label="2 selected"]))
    view |> element("#sync-selected-agents") |> render_click()
    assert has_element?(view, "dialog#host-agent-sync-modal", "2 agents")
    assert has_element?(view, "#host-agent-sync-modal li", "alpha")
    assert has_element?(view, "#host-agent-sync-modal li", "beta")
    refute has_element?(view, "#host-agent-sync-modal li", "gamma")
    refute_received {:agent_push, "skill_action_request", _}
    view |> element("#confirm-sync-selected-agents") |> render_click()
    refute has_element?(view, "#host-agent-sync-modal")
    render_click(view, "confirm_sync_selected_agents")
    assert has_element?(view, "#sync-selected-agents[disabled]")
    render_click(view, "sync_selected_agents")

    for _ <- 1..2 do
      assert_receive {:agent_push, "skill_action_request",
                      %{"operation" => "sync", "call_id" => id}},
                     1_000

      assert host = Enum.find([a, b], &AgentManage.skill_action_pending?(&1.id, id))
      counts = Map.new(~w(installed updated removed unchanged conflicts failed), &{&1, 0})
      counts = if host == a, do: counts, else: Map.put(counts, "failed", 1)
      :ok = AgentManage.complete_skill_action(host.id, id, %{"ok" => true, "result" => counts})
    end

    html = render_async(view)
    assert html =~ "Cloud sync complete."
    assert html =~ "Skill sync failed"
    refute has_element?(view, "#select-agent-#{a.id}[checked]")
    assert has_element?(view, "#select-agent-#{b.id}[checked]")
    refute_received {:agent_push, "skill_action_request", _}
    :ok = AgentManage.disconnect(b.id)
    assert has_element?(view, "#sync-selected-agents[disabled]")
  end

  test "cancelling or losing a selected agent invalidates confirmation without syncing", %{
    conn: conn
  } do
    a = connected("alpha")
    b = connected("beta")
    {:ok, view, _} = live(conn, "/system/host-agents")
    view |> element("#select-all-agents") |> render_click()
    view |> element("#sync-selected-agents") |> render_click()
    view |> element("#host-agent-sync-modal button", "Cancel") |> render_click()
    refute has_element?(view, "#host-agent-sync-modal")
    assert has_element?(view, "#select-agent-#{a.id}[checked]")
    render_click(view, "confirm_sync_selected_agents")
    view |> element("#sync-selected-agents") |> render_click()
    :ok = AgentManage.disconnect(b.id)
    render_click(view, "confirm_sync_selected_agents")
    refute has_element?(view, "#host-agent-sync-modal")
    assert has_element?(view, "#select-agent-#{a.id}[checked]")
    refute_receive {:agent_push, "skill_action_request", _}
  end

  test "a pending refresh blocks sync and a conflict stays selected for review", %{conn: conn} do
    host = connected("busy")
    {:ok, view, _} = live(conn, "/system/host-agents")
    view |> element("#select-agent-#{host.id}") |> render_click()

    task =
      Task.async(fn -> AgentManage.skill_action_request(host.id, %{"operation" => "refresh"}) end)

    assert_receive {:agent_push, "skill_action_request", %{"call_id" => refresh}}, 1_000
    view |> element("#sync-selected-agents") |> render_click()
    view |> element("#confirm-sync-selected-agents") |> render_click()
    assert render_async(view) =~ "Agent busy."
    refute_received {:agent_push, "skill_action_request", _}

    :ok =
      AgentManage.complete_skill_action(host.id, refresh, %{
        "ok" => false,
        "error" => "refresh_failed"
      })

    assert {:error, _} = Task.await(task)

    view |> element("#sync-selected-agents") |> render_click()
    view |> element("#confirm-sync-selected-agents") |> render_click()
    assert_receive {:agent_push, "skill_action_request", %{"call_id" => sync}}, 1_000
    counts = Map.new(~w(installed updated removed unchanged failed), &{&1, 0})

    :ok =
      AgentManage.complete_skill_action(host.id, sync, %{
        "ok" => true,
        "result" => Map.put(counts, "conflicts", 1)
      })

    assert render_async(view) =~ "Local skills with the same name were kept."
    assert has_element?(view, "#select-agent-#{host.id}[checked]")
  end

  defp connected(name, supported \\ true) do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: name})

    :ok =
      AgentManage.register_connection(host, token, self(), %{skill_controls_supported: supported})

    host
  end
end
