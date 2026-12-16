defmodule Backplane.Admin.HostConfigFileLiveTest do
  use Backplane.Admin.LiveCase

  alias Backplane.Admin.Audit
  alias Backplane.Skills.{AgentManage, Hosts}

  setup do
    AgentManage.clear()
    on_exit(fn -> AgentManage.clear() end)
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "config-editor-host"})
    %{host: host, token: token}
  end

  test "Config and MCP have independent navigation entries", %{
    conn: conn,
    host: host,
    token: token
  } do
    path = "/system/host-agents/#{host.id}"
    {:ok, view, _} = live(conn, path <> "/config")
    assert has_element?(view, "#agent-tab-config[aria-current=page]")
    assert has_element?(view, "#host-agent-menu-configuration #agent-tab-config")
    assert has_element?(view, "#host-agent-menu-capabilities #agent-tab-mcp")
    assert has_element?(view, "#host-agent-panel", "Host Agent is offline")
    refute has_element?(view, "#host-config-file-form")
    refute has_element?(view, "#host-mcp-selection")

    :ok = AgentManage.register_connection(host, token, self(), %{})
    send(view.pid, :agents_changed)
    assert has_element?(view, "#host-agent-panel", "Update this Host Agent")
    refute_received {:agent_push, "config_file_request", _}

    view |> element("#agent-tab-mcp") |> render_click()
    assert_patch(view, path <> "/mcp")
    assert has_element?(view, "#agent-tab-mcp[aria-current=page]")
    assert has_element?(view, "#host-mcp-selection")
    assert has_element?(view, "#host-agent-panel", "Proxied MCP")
    refute has_element?(view, "#host-agent-panel", "Configuration file")
  end

  test "reads the selected host file, preserves drafts on reports and waits for save confirmation",
       %{conn: conn, host: host, token: token} do
    :ok = AgentManage.register_connection(host, token, self(), %{config_file_supported: true})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/config?section=setup")
    assert has_element?(view, "#host-config-file-panel[hidden]")
    refute_received {:agent_push, "config_file_request", _}
    view |> element("#host-config-tab-file") |> render_click()

    assert_receive {:agent_push, "config_file_request",
                    %{"call_id" => read, "operation" => "read"}}

    file = %{
      "format" => "toml",
      "path" => "/config/active.toml",
      "revision" => "first",
      "content" => "[agent]\ninterval_ms = 60000\n"
    }

    reply_file(host, read, file)
    assert render_async(view) =~ "TOML configuration"

    assert has_element?(
             view,
             "#host-config-file-panel .settings-section .settings-row",
             "/config/active.toml"
           )

    assert has_element?(
             view,
             "#host-config-file-form #host-config-content",
             "interval_ms = 60000"
           )

    draft = "[agent]\ninterval_ms = 30000\n"
    params = %{host_config_file: %{content: draft}}
    view |> form("#host-config-file-form", params) |> render_change()
    view |> element("#host-config-tab-setup") |> render_click()
    assert has_element?(view, "#host-config-file-panel[hidden]")
    :ok = AgentManage.report_config(host.id, %{"targets" => []})
    send(view.pid, :agents_changed)
    assert has_element?(view, "#host-config-tab-setup[aria-current=page]")
    view |> element("#host-config-tab-file") |> render_click()
    assert has_element?(view, "#host-config-content", "interval_ms = 30000")
    refute_received {:agent_push, "config_file_request", _}

    view |> form("#host-config-file-form", params) |> render_submit()

    assert_receive {:agent_push, "config_file_request",
                    %{
                      "call_id" => write,
                      "operation" => "write",
                      "revision" => "first",
                      "content" => ^draft
                    }}

    assert has_element?(view, "#save-host-config-file[disabled]")
    assert Audit.list() == []

    :ok =
      AgentManage.complete_config_file(host.id, write, %{"ok" => false, "error" => "conflict"})

    assert render_async(view) =~ "The file changed on the host"
    assert has_element?(view, "#host-config-content", "interval_ms = 30000")
    assert has_element?(view, "#save-host-config-file[disabled]")
    assert has_element?(view, "#reload-host-config-file[data-confirm]")
    assert Audit.list() == []

    view |> element("#reload-host-config-file") |> render_click()

    assert_receive {:agent_push, "config_file_request",
                    %{"call_id" => reload, "operation" => "read"}}

    reply_file(host, reload, %{file | "revision" => "second", "content" => "interval_ms = 45000"})
    assert render_async(view) =~ "interval_ms = 45000"
    view |> form("#host-config-file-form", params) |> render_submit()

    assert_receive {:agent_push, "config_file_request",
                    %{
                      "call_id" => save,
                      "operation" => "write",
                      "revision" => "second",
                      "content" => ^draft
                    }}

    reply_file(host, save, %{file | "revision" => "third", "content" => draft})
    assert render_async(view) =~ "Saved on the host"
    assert [%{action: "host_agent.config_file.update", target_id: id}] = Audit.list()
    assert id == host.id

    assert %{"host_config_file" => "[FILTERED]"} =
             Phoenix.Logger.filter_values(%{"host_config_file" => %{"content" => draft}})
  end

  test "a disconnect during a save preserves the draft and requires a fresh read",
       %{conn: conn, host: host, token: token} do
    :ok = AgentManage.register_connection(host, token, self(), %{config_file_supported: true})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/config")
    assert_receive {:agent_push, "config_file_request", %{"call_id" => read}}

    reply_file(host, read, %{
      "format" => "yaml",
      "path" => "/host/agent.yaml",
      "revision" => "original",
      "content" => "agent: {}"
    })

    render_async(view)

    view
    |> form("#host-config-file-form", host_config_file: %{content: "# my draft"})
    |> render_submit()

    assert_receive {:agent_push, "config_file_request", %{"operation" => "write"}}
    :ok = AgentManage.disconnect(host.id)
    assert render_async(view) =~ "The host did not confirm the save"
    assert has_element?(view, "#host-config-content", "# my draft")
    assert Audit.list() == []

    :ok = AgentManage.register_connection(host, token, self(), %{config_file_supported: true})
    send(view.pid, :agents_changed)
    assert has_element?(view, "#save-host-config-file[disabled]")
    refute has_element?(view, "#reload-host-config-file[disabled]")
  end

  defp reply_file(host, call_id, file) do
    assert :ok =
             AgentManage.complete_config_file(host.id, call_id, %{"ok" => true, "result" => file})
  end
end
