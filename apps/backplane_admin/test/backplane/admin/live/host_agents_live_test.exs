defmodule Backplane.Admin.HostAgentsLiveTest do
  use Backplane.Admin.LiveCase

  alias Backplane.Repo
  alias Backplane.Skills.{AgentManage, AgentMcpServers, DesiredState, Hosts, Revision, Skill}

  setup do
    AgentManage.clear()
    on_exit(fn -> AgentManage.clear() end)
  end

  test "host menu navigates to the inventory and saves multiple directories for that host", %{
    conn: conn
  } do
    {:ok, host} = Hosts.create_agent(%{name: "inventory-host"})
    :ok = AgentManage.report_config(host.id, %{"targets" => []})

    :ok =
      AgentManage.report_skill_inventory(host.id, %{
        "active_directory" => "/tmp/host-skills",
        "directories" => [
          %{
            "path" => "/tmp/host-skills",
            "status" => "available",
            "skills" => [
              %{"name" => "existing-local", "managed" => false},
              %{"name" => "deployed", "managed" => true}
            ]
          }
        ],
        "truncated" => false
      })

    path = "/system/host-agents/#{host.id}"
    {:ok, view, _html} = live(conn, path <> "/overview")
    assert has_element?(view, "#agent-tab-overview")
    view |> element("#agent-tab-skills") |> render_click()
    assert_patch(view, path <> "/skills")
    assert has_element?(view, "#agent-tab-skills")
    assert has_element?(view, "#host-installed-skills tr", ~r/existing-local.*Local/s)
    assert has_element?(view, "#host-installed-skills tr", ~r/deployed.*Synced/s)
    assert has_element?(view, "#host-skill-active-directory", "/tmp/host-skills")
    refute has_element?(view, "#host-skill-selection")

    view |> form("#host-skill-inventory-search", query: "existing") |> render_change()
    refute has_element?(view, "#host-installed-skills tr", "deployed")

    view |> element("#configure-host-skills") |> render_click()
    modal = "dialog#host-skill-deployment-modal"
    assert has_element?(view, modal <> " #host-skill-selection")
    assert has_element?(view, modal <> " button[type=submit][form=host-skill-selection]")
    assert has_element?(view, "#host-skill-directory-options option[value='/tmp/host-skills']")
    assert has_element?(view, "#host-skill-directory-0[value='~/.agents/skills']")

    view
    |> form("#host-skill-selection", selection: %{directories: %{"0" => "/tmp/host-skills"}})
    |> render_change()

    view |> element("#add-host-skill-directory") |> render_click()
    assert has_element?(view, "#host-skill-directory-0[value='/tmp/host-skills']")

    form_id = "#host-skill-selection"
    view |> form(form_id, selection: %{directories: %{"1" => "../relative"}}) |> render_submit()

    assert has_element?(view, modal <> " [role=alert]", "Use an absolute path")
    assert has_element?(view, "#host-skill-directory-1[value='../relative']")
    assert Hosts.get_host(host.id).skill_selection == host.skill_selection

    view
    |> form(form_id, selection: %{directories: %{"1" => "~/custom-skills"}})
    |> render_submit()

    refute has_element?(view, modal)
    assert has_element?(view, "#host-installed-skills tr", "existing-local")
    refute has_element?(view, "#host-installed-skills tr", "deployed")

    assert Hosts.get_host(host.id).skill_selection["directories"] ==
             ["/tmp/host-skills", "~/custom-skills"]

    view |> element("#configure-host-skills") |> render_click()
    view |> form(form_id, selection: %{directories: %{"1" => "~/unsaved"}}) |> render_change()
    view |> element("#remove-host-skill-directory-0") |> render_click()
    assert has_element?(view, "#host-skill-directory-1[value='~/unsaved']")
    view |> element(modal <> " button", "Cancel") |> render_click()
    refute has_element?(view, modal)
    view |> element("#configure-host-skills") |> render_click()
    assert has_element?(view, "#host-skill-directory-0[value='/tmp/host-skills']")
    assert has_element?(view, "#host-skill-directory-1[value='~/custom-skills']")
  end

  test "removing every deployment directory saves an explicit empty list", %{conn: conn} do
    {:ok, host} = Hosts.create_agent(%{name: "empty-directories"})
    {:ok, view, _html} = live(conn, "/system/host-agents/#{host.id}/skills")
    view |> element("#configure-host-skills") |> render_click()
    view |> element("#remove-host-skill-directory-0") |> render_click()

    view
    |> form("#host-skill-selection")
    |> render_change(%{selection: %{directories: %{"0" => "/late-input"}}})

    refute has_element?(view, "input[list=host-skill-directory-options]")
    view |> form("#host-skill-selection") |> render_submit()
    assert Hosts.get_host(host.id).skill_selection["directories"] == []
    refute has_element?(view, "#host-skill-deployment-modal")

    view |> element("#configure-host-skills") |> render_click()
    assert has_element?(view, "#add-host-skill-directory")
    refute has_element?(view, "input[list=host-skill-directory-options]")
  end

  test "installed skills update on reports and remain visible after disconnect", %{conn: conn} do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "inventory-updates"})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/skills")
    table = "table#host-installed-skills"
    empty = "No skills found in the scanned directories."

    assert has_element?(view, table)
    assert has_element?(view, "#host-skill-inventory", ~r/offline/i)
    refute has_element?(view, "#host-skill-inventory", empty)

    :ok = AgentManage.register_connection(host, token, self(), %{})
    directory = %{"path" => "/skills", "status" => "available", "skills" => []}

    inventory = %{
      "directories" => [directory],
      "active_directories" => ["/first", "/second"],
      "active_directory" => "/legacy",
      "truncated" => false
    }

    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    assert has_element?(view, table)
    assert has_element?(view, "#host-skill-inventory", empty)
    assert has_element?(view, "#host-skill-active-directory", "/first")
    assert has_element?(view, "#host-skill-active-directory", "/second")
    refute has_element?(view, "#host-skill-active-directory", "/legacy")

    directory = %{directory | "skills" => [%{"name" => "installed-later", "managed" => false}]}

    :ok =
      AgentManage.report_skill_inventory(
        host.id,
        %{inventory | "directories" => [directory]},
        self()
      )

    assert has_element?(view, table <> " tbody tr", "installed-later")

    :ok = AgentManage.disconnect(host.id)
    assert has_element?(view, "#host-skill-inventory", "Showing the last reported inventory.")
    assert has_element?(view, table <> " tbody tr", "installed-later")
  end

  test "skill selection spans pages and combines search and sync status", %{conn: conn} do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "filtered-host-skills"})
    :ok = AgentManage.register_connection(host, token, self(), %{})
    local = for index <- 1..26, do: %{"name" => "entry-#{index}", "managed" => false}

    inventory = %{
      "directories" => [
        %{"path" => "/first", "status" => "available", "skills" => local},
        %{
          "path" => "/second",
          "status" => "available",
          "skills" => [%{"name" => "entry-1", "managed" => true}]
        }
      ],
      "truncated" => false
    }

    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/skills")
    header = "#host-installed-skills thead tr th:first-child #host-skill-select-page"
    assert has_element?(view, header <> "[aria-checked=false]")
    view |> element("#host-skill-select-page") |> render_click()
    assert has_element?(view, "#host-skill-selected-count", "25 selected")
    view |> element("#host-skill-inventory-pages-next button") |> render_click()
    refute has_element?(view, "input[phx-value-path='/second'][checked]")
    view |> element("input[phx-value-path='/second'][phx-value-name='entry-1']") |> render_click()
    assert has_element?(view, header <> "[aria-checked=mixed]")
    assert has_element?(view, "#host-skill-selected-count", "26 selected")
    assert has_element?(view, "#host-skill-delete-selected[disabled]")
    assert has_element?(view, "#host-skill-upload-selected[disabled]")
    assert has_element?(view, "#host-skill-inventory", "does not support")

    search = "#host-skill-inventory-search"
    view |> form(search, status: "synced", query: "entry-1") |> render_change()
    refute has_element?(view, "input[phx-value-path='/first']")
    assert has_element?(view, "input[phx-value-path='/second'][checked]")
    assert has_element?(view, header <> "[aria-checked=true]")
    view |> element("#host-skill-select-page") |> render_click()
    assert has_element?(view, "#host-skill-selected-count", "25 selected")

    view |> form(search, status: "local", query: "entry-25") |> render_change()
    assert has_element?(view, "input[phx-value-name='entry-25'][checked]")
    refute has_element?(view, "input[phx-value-name='entry-1']")
    :ok = AgentManage.disconnect(host.id)
    assert has_element?(view, "#host-skill-inventory", "Connect this Host Agent")
    assert has_element?(view, "#host-skill-upload-selected[disabled]")
    view |> element("#host-skill-clear-selection") |> render_click()
    assert has_element?(view, "#host-skill-selected-count", "0 selected")
  end

  test "refresh awaits the first inventory and cloud sync reports conflicts and failures", %{
    conn: conn
  } do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "host-skill-controls"})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/skills")
    refresh = "#refresh-host-skills"
    sync = "#sync-host-skills"
    result = "#host-skill-control-result"
    assert has_element?(view, refresh <> "[disabled]")
    assert has_element?(view, sync <> "[disabled]")
    :ok = AgentManage.register_connection(host, token, self(), %{})
    assert has_element?(view, "#host-skill-inventory", "Update this Host Agent")
    assert has_element?(view, refresh <> "[disabled]")

    :ok = AgentManage.register_connection(host, token, self(), %{skill_controls_supported: true})
    refute has_element?(view, sync <> "[disabled]")
    view |> element(refresh) |> render_click()

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "refresh", "call_id" => id}},
                   1_000

    assert has_element?(view, refresh <> "[disabled]")
    assert has_element?(view, sync <> "[disabled]")
    refute has_element?(view, result)

    inventory = %{
      "directories" => [
        %{
          "path" => "/skills",
          "status" => "available",
          "skills" => [
            %{"name" => "manual", "managed" => true, "disable_model_invocation" => true},
            %{"name" => "legacy", "managed" => false}
          ]
        }
      ],
      "truncated" => false
    }

    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    assert has_element?(view, "#host-installed-skills tbody tr", ~r/manual.*Manual only/s)
    assert has_element?(view, "#host-installed-skills [title*='disable-model-invocation: true']")
    refute has_element?(view, "#host-installed-skills tbody tr", ~r/legacy.*Manual only/s)
    :ok = AgentManage.complete_skill_action(host.id, id, %{"ok" => true, "result" => %{}})
    assert render_async(view) =~ "Installed skills refreshed."

    view |> element("input[phx-value-name=legacy]") |> render_click()
    view |> element(sync) |> render_click()

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "sync", "call_id" => id}},
                   1_000

    counts = %{
      "installed" => 2,
      "updated" => 3,
      "removed" => 4,
      "unchanged" => 5,
      "conflicts" => 1,
      "failed" => 6
    }

    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    :ok = AgentManage.complete_skill_action(host.id, id, %{"ok" => true, "result" => counts})
    render_async(view)
    assert has_element?(view, result, "Cloud sync finished with failures.")
    assert has_element?(view, result, "Local skills with the same name were kept.")

    for {label, count} <- counts do
      assert has_element?(view, result <> " dl div", ~r/#{String.capitalize(label)}\s*#{count}/)
    end

    refute has_element?(view, result, "Cloud sync complete.")
    assert has_element?(view, "input[phx-value-name=legacy][checked]")
  end

  test "bulk actions confirm host directories and keep failed entries selected for retry", %{
    conn: conn
  } do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "bulk-host-skills"})
    :ok = AgentManage.register_connection(host, token, self(), %{skill_actions_supported: true})
    first = %{"path" => "/first", "name" => "shared"}
    second = %{"path" => "/second", "name" => "shared"}

    inventory = %{
      "truncated" => false,
      "directories" =>
        for {entry, synced} <- [{first, true}, {second, false}] do
          %{
            "path" => entry["path"],
            "status" => "available",
            "skills" => [%{"name" => entry["name"], "managed" => synced}]
          }
        end
    }

    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/skills")
    view |> element("#host-skill-select-page") |> render_click()
    view |> element("#host-skill-delete-selected") |> render_click()
    assert has_element?(view, "#host-skill-delete-modal", host.name)
    assert has_element?(view, "#host-skill-delete-modal", "/first/shared")
    assert has_element?(view, "#host-skill-delete-modal", "/second/shared")
    view |> element("#host-skill-delete-modal button", "Cancel") |> render_click()
    refute has_element?(view, "#host-skill-delete-modal")
    refute_received {:agent_push, "skill_action_request", _}

    view |> element("#host-skill-delete-selected") |> render_click()
    view |> element("#confirm-host-skill-delete") |> render_click()
    assert has_element?(view, "#host-skill-upload-selected[disabled]")
    assert has_element?(view, "#host-skill-delete-selected[disabled]")

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "delete", "path" => "/first", "call_id" => id}},
                   1_000

    :ok =
      AgentManage.complete_skill_action(host.id, id, %{
        "ok" => true,
        "result" => %{"removed" => [first]}
      })

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "delete", "path" => "/second", "call_id" => id}},
                   1_000

    :ok =
      AgentManage.complete_skill_action(host.id, id, %{"ok" => false, "error" => "unsafe_path"})

    render_async(view)

    assert has_element?(view, "#host-skill-action-result", "Deleted 1.")
    assert has_element?(view, "#host-skill-action-result", "Failed 1.")
    assert has_element?(view, "#host-skill-action-result li", ~r|/second/shared.*Unsafe path|s)
    refute has_element?(view, "input[phx-value-path='/first']")
    assert has_element?(view, "input[phx-value-path='/second'][checked]")
    assert has_element?(view, "#host-skill-selected-count", "1 selected")

    view |> element("#host-skill-upload-selected") |> render_click()

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "export", "path" => "/second", "call_id" => id}},
                   1_000

    :ok =
      AgentManage.complete_skill_action(host.id, id, %{"ok" => false, "error" => "stale_skill"})

    render_async(view)
    assert has_element?(view, "#host-skill-action-result a[href='/skills/upload']")
    assert has_element?(view, "#host-skill-action-result li", "The skill changed on the host.")
    assert has_element?(view, "#host-skill-upload-selected", "Upload (1)")
  end

  test "the host Skills tab saves groups and individual exceptions for one host", %{conn: conn} do
    {:ok, host} = Hosts.create_agent(%{name: "skills-host"})
    {:ok, other} = Hosts.create_agent(%{name: "other-skills-host"})

    insert_catalog_skill("android", tags: ["mobile"])
    insert_catalog_skill("ios", category: "Debugging")
    insert_catalog_skill("helper")

    path = "/system/host-agents/#{host.id}/skills"
    {:ok, view, _html} = live(conn, path)
    view |> element("#configure-host-skills") |> render_click()
    assert has_element?(view, "#host-skill-directory-0[value='~/.agents/skills']")
    assert has_element?(view, "#host-skill-mode option[value=all][selected]")

    view |> form("#host-skill-selection", selection: %{mode: "selected"}) |> render_change()
    params = %{mode: "selected", groups: "true", tags: ["mobile"], categories: ["Debugging"]}
    view |> form("#host-skill-selection", selection: params) |> render_change()
    assert has_element?(view, ~s(input[phx-value-id="android"][checked]))
    assert has_element?(view, ~s(input[phx-value-id="ios"][checked]))
    view |> element(~s(input[phx-value-id="android"])) |> render_click()
    view |> element(~s(input[phx-value-id="helper"])) |> render_click()
    view |> form("#host-skill-selection", selection: params) |> render_submit()

    refute has_element?(view, "#host-skill-deployment-modal")

    assert {:ok, %{skills: [%{slug: "helper"}, %{slug: "ios"}]}} =
             DesiredState.for_host(Hosts.get_host(host.id))

    assert Hosts.get_host(host.id).skill_selection["directories"] == ["~/.agents/skills"]

    assert {:ok, %{skills: [%{slug: "android"}, %{slug: "helper"}, %{slug: "ios"}]}} =
             DesiredState.for_host(other)

    {:ok, reopened, _html} = live(conn, path)
    reopened |> element("#configure-host-skills") |> render_click()
    refute has_element?(reopened, ~s(input[phx-value-id="android"][checked]))
    assert has_element?(reopened, ~s(input[phx-value-id="helper"][checked]))
  end

  test "cloud catalog matches published slugs to host inventory, including in all mode", %{
    conn: conn
  } do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "catalog-on-host"})
    :ok = AgentManage.register_connection(host, token, self(), %{})
    insert_catalog_skill("remote-one", name: "Manual Helper", manual: true)
    insert_catalog_skill("remote-two", name: "Another skill")
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/skills")
    view |> element("#configure-host-skills") |> render_click()
    row = "#host-skill-catalog tr"
    assert has_element?(view, row, ~r/Manual Helper.*Manual only.*Unknown/s)
    refute has_element?(view, "#host-skill-catalog input[type=checkbox]")
    refute has_element?(view, row, ~r/Another skill.*Manual only/s)

    readable = %{
      "path" => "/skills",
      "status" => "available",
      "skills" => [%{"name" => "remote-one", "managed" => false}]
    }

    inventory = %{"directories" => [readable], "truncated" => true}
    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    assert has_element?(view, row, ~r/Manual Helper.*Present/s)
    assert has_element?(view, row, ~r/Another skill.*Unknown/s)

    unreadable = %{"path" => "/private", "status" => "unavailable", "skills" => []}

    :ok =
      AgentManage.report_skill_inventory(
        host.id,
        %{"directories" => [readable, unreadable], "truncated" => false},
        self()
      )

    assert has_element?(view, row, ~r/Another skill.*Unknown/s)

    missing_report =
      %{inventory | "truncated" => false} |> Map.put("active_directories", ["/not-reported"])

    :ok = AgentManage.report_skill_inventory(host.id, missing_report, self())
    assert has_element?(view, row, ~r/Another skill.*Unknown/s)
    :ok = AgentManage.report_skill_inventory(host.id, %{inventory | "truncated" => false}, self())
    assert has_element?(view, row, ~r/Another skill.*Not found/s)
    view |> form("#host-skill-search", query: "Manual Helper") |> render_change()
    assert has_element?(view, row, ~r/Manual Helper.*Present/s)
    refute has_element?(view, row, "Another skill")

    :ok = AgentManage.disconnect(host.id)

    assert has_element?(
             view,
             "#host-skill-deployment-modal",
             "Showing the last reported inventory."
           )

    assert has_element?(view, row, ~r/Manual Helper.*Present/s)
  end

  defp insert_catalog_skill(slug, opts \\ []) do
    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, slug), case: :lower)
    revision = String.replace_prefix(digest, "sha256:", "r-")

    Repo.insert!(%Skill{
      id: slug,
      slug: slug,
      name: Keyword.get(opts, :name, slug),
      content: "# " <> slug,
      tags: Keyword.get(opts, :tags, []),
      category: opts[:category],
      current_revision: revision,
      publication_status: "ready",
      source_kind: "github"
    })

    Repo.insert!(%Revision{
      skill_id: slug,
      revision: revision,
      artifact_digest: digest,
      blob_ref: "sha256/#{String.replace_prefix(digest, "sha256:", "")}.tar.gz",
      manifest: %{"document_metadata" => %{"disable-model-invocation" => opts[:manual] == true}},
      published_at: DateTime.utc_now()
    })
  end

  test "the Host Agent MCP catalog and host selection share the same entries", %{conn: conn} do
    {:ok, host} = Hosts.create_agent(%{name: "mcp-host"})
    {:ok, other_host} = Hosts.create_agent(%{name: "other-mcp-host"})

    {:ok, global} =
      AgentMcpServers.create(%{
        name: "Sample MCP",
        prefix: "sample",
        url: "http://localhost:4343/mcp"
      })

    {:ok, private} =
      AgentMcpServers.create(%{
        name: "Other Host MCP",
        prefix: "private",
        url: "http://localhost:4344/mcp",
        host_id: other_host.id
      })

    {:ok, catalog, _} = live(conn, "/mcp/agent")
    assert has_element?(catalog, "h1", "Host Agent MCP")
    assert has_element?(catalog, "#host-mcp-catalog-cdp", "backplane_cdp")
    assert has_element?(catalog, "#host-agent-mcp-catalog", "Sample MCP")
    refute has_element?(catalog, "#host-agent-mcp-catalog th", "Connection")
    refute has_element?(catalog, "h2", "Backplane MCP Services")

    path = "/system/host-agents/#{host.id}/config"
    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, ~s(input[value="builtin:cdp"][checked]))
    assert has_element?(view, ~s|input[value="#{global.id}"]:not([checked])|)
    refute has_element?(view, ~s(input[value="#{private.id}"]))

    view
    |> form("#host-mcp-selection", mcp: %{selection: ["builtin:cdp", global.id]})
    |> render_submit()

    {:ok, updated} = DesiredState.for_host(Hosts.get_host(host.id))
    assert updated.native_mcp_prefixes == ["cdp"]
    assert [%{id: id}] = updated.mcp_servers
    assert id == global.id

    {:ok, other} = DesiredState.for_host(Hosts.get_host(other_host.id))
    assert "day" in other.native_mcp_prefixes
    assert other.mcp_servers == []
    assert {:error, :invalid_mcp_selection} = AgentMcpServers.select_for_host(host, [private.id])

    {:ok, reopened, _html} = live(conn, path)
    assert has_element?(reopened, ~s(input[value="#{global.id}"][checked]))

    render_submit(reopened, "save_host_mcp", %{"mcp" => %{"present" => "true"}})
    assert Hosts.get_host(host.id).mcp_selection == []
  end

  test "Proxied saves selected Backplane servers for the chosen host", %{conn: conn} do
    alias Backplane.Registry.ToolRegistry

    {:ok, host} = Hosts.create_agent(%{name: "proxied-mcp-host"})
    {:ok, other} = Hosts.create_agent(%{name: "other-proxied-host"})
    on_exit(fn -> ToolRegistry.deregister_managed("proxy_fixture") end)

    :ok =
      ToolRegistry.register_managed("proxy_fixture", [
        %{
          name: "proxy_fixture::echo",
          description: "Echo",
          input_schema: %{},
          handler: &{:ok, &1}
        }
      ])

    {:ok, view, _html} = live(conn, "/mcp/agent")
    view |> element(~s(a[href="/mcp/agent/proxied"])) |> render_click()
    assert_patch(view, "/mcp/agent/proxied")
    assert has_element?(view, "a[aria-current=page]", "Proxied")
    refute has_element?(view, "#host-agent-mcp-catalog")

    view
    |> form("#proxied-mcp-host", host: %{id: host.id})
    |> render_change()

    assert_patch(view, "/mcp/agent/proxied?host=#{host.id}")

    view
    |> form("#proxied-mcp-selection", proxied: %{selection: ["managed:proxy_fixture"]})
    |> render_submit()

    assert Hosts.get_host(host.id).mcp_proxy_selection == ["managed:proxy_fixture"]
    assert Hosts.get_host(other.id).mcp_proxy_selection == []
    assert has_element?(view, ~s(input[value="managed:proxy_fixture"][checked]))

    render_submit(view, "save_proxied_mcp", %{"proxied" => %{"present" => "true"}})
    assert Hosts.get_host(host.id).mcp_proxy_selection == []
  end

  test "/system/host-agents lists durable agents with manager runtime state", %{conn: conn} do
    assert {:ok, offline_host} = Hosts.create_agent(%{"name" => "offline-host"})
    assert {:ok, host, auth_token, _token} = Hosts.create_agent_with_token(%{"name" => "t430"})

    assert :ok =
             AgentManage.register_connection(host, auth_token, self(), %{
               connect_ip: "203.0.113.7",
               connect_ip_source: "x-real-ip"
             })

    assert :ok =
             AgentManage.update_runtime(host.id, %{
               "status" => "online",
               "agent_version" => "0.1.0",
               "targets" => [%{"name" => "agents"}, %{"name" => "commands"}]
             })

    {:ok, view, html} = live(conn, "/system/host-agents")

    assert html =~ "Host Agent Management"
    assert has_element?(view, "#host-agents-table", "t430")
    assert has_element?(view, "#host-agents-table", "offline-host")
    assert html =~ "203.0.113.7"
    assert html =~ "0.1.0"
    assert html =~ "agents, commands"
    assert html =~ ~s(href="/system/host-agents/#{host.id}/overview")
    assert html =~ ~s(href="/system/host-agents/#{offline_host.id}/overview")
    refute html =~ "Agent Auth"
    refute html =~ "Agent Live"
    refute html =~ ~s(href="/system/host-agents/manage")
    refute html =~ ~s(href="/system/host-agents/auth")
    refute html =~ "Disconnect"
  end

  test "creating an agent stays on the list and reveals its initial token", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/system/host-agents")

    view
    |> element("#open-agent-modal")
    |> render_click()

    assert [] = Backplane.Admin.Audit.list()

    html =
      view
      |> form("#host-agent-form", %{"agent" => %{"name" => "new-host"}})
      |> render_submit()

    assert html =~ "new-host"
    assert html =~ "bha_"
    assert [%{host: %{id: host_id, name: "new-host"}}] = AgentManage.list_agents()

    assert [%{action: "host_agent.create", target_id: ^host_id} = event] =
             Backplane.Admin.Audit.list()

    refute inspect(event) =~ "bha_"
  end

  test "creating an agent has no memory scope input", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/system/host-agents")
    view |> element("#open-agent-modal") |> render_click()
    refute has_element?(view, "#agent-memory-scope")

    view
    |> form("#host-agent-form", %{"agent" => %{"name" => "  scoped-host  "}})
    |> render_submit()

    assert %{name: "scoped-host"} = Enum.find(Hosts.list_hosts(), &(&1.name == "scoped-host"))
  end

  test "host config and memory sync show last known reports as stale without secrets", %{
    conn: conn
  } do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "reported-memory-host"})
    :ok = AgentManage.register_connection(host, token, self(), %{})

    :ok =
      AgentManage.update_runtime(host.id, %{
        "memory" => %{
          "status" => "available",
          "outbox_pending" => 3,
          "outbox_failed" => 1,
          "local_records" => 17,
          "last_sync_at" => "2026-11-09T01:00:00Z",
          "last_error" => "sync: gateway rejected kind"
        }
      })

    :ok =
      AgentManage.report_config(host.id, %{
        "memory" => %{"enabled" => true, "api_key" => "secret-not-rendered"},
        "local_settings_applied_at" => "2026-10-20T01:00:00Z"
      })

    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/config")
    assert has_element?(view, "#host-local-settings-report", "2026-10-20T01:00:00Z")
    refute render(view) =~ "secret-not-rendered"
    :ok = AgentManage.disconnect(host.id)
    assert has_element?(view, "#host-report-stale", "stale")
    {:ok, sync, _} = live(conn, "/system/host-agents/#{host.id}/sync")
    assert has_element?(sync, "#host-memory-health", "Pending uploads: 3")
    assert has_element?(sync, "#host-memory-health", "Failed uploads: 1")
    assert has_element?(sync, "#host-memory-health", "sync: gateway rejected kind")
    assert has_element?(sync, "#host-memory-health", "Local records: 17")
    assert has_element?(sync, "#host-memory-health", "2026-11-09T01:00:00Z")
    refute has_element?(sync, "#host-memory-health", "Mirror")
    assert has_element?(sync, "#host-memory-health", "stale")
  end

  test "unreported memory health is unavailable", %{conn: conn} do
    {:ok, host} = Hosts.create_agent(%{"name" => "unreported-memory-host"})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/sync")
    assert has_element?(view, "#host-memory-health", "Unavailable")
  end

  for {name, failed, error, badge?, shown?} <- [
        {"failed with nil error", 2, nil, true, false},
        {"failed with blank error", 2, "", true, false},
        {"no failures with an error", 0, "sync: stale boom", false, true}
      ] do
    test "memory health #{name}", %{conn: conn} do
      {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "h-#{unquote(name)}"})
      :ok = AgentManage.register_connection(host, token, self(), %{})

      :ok =
        AgentManage.update_runtime(host.id, %{
          "memory" => %{
            "status" => "available",
            "outbox_pending" => 0,
            "outbox_failed" => unquote(failed),
            "last_error" => unquote(error)
          }
        })

      {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/sync")
      assert has_element?(view, "#host-memory-health", "Failed uploads: #{unquote(failed)}")
      assert has_element?(view, "#host-memory-health", "Needs attention") == unquote(badge?)

      assert has_element?(view, "#host-memory-health", "Last error") ==
               unquote(shown?)

      if unquote(shown?),
        do: assert(has_element?(view, "#host-memory-health", "sync: stale boom"))
    end
  end

  test "unavailable memory store shows not running message", %{conn: conn} do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "unavailable-mem"})
    :ok = AgentManage.register_connection(host, token, self(), %{})
    :ok = AgentManage.update_runtime(host.id, %{"memory" => %{"status" => "unavailable"}})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/sync")
    assert has_element?(view, "#host-memory-health", "Local memory store is not running")
    assert has_element?(view, "#host-memory-health", "Last heartbeat")
  end

  test "failed uploads show the newest failed upload's reason", %{conn: conn} do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "failed-reason-host"})
    :ok = AgentManage.register_connection(host, token, self(), %{})

    :ok =
      AgentManage.update_runtime(host.id, %{
        "memory" => %{
          "status" => "available",
          "outbox_failed" => 1,
          "last_failed_error" => "invalid: kind is invalid"
        }
      })

    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/sync")
    assert has_element?(view, "#host-memory-failed-error", "invalid: kind is invalid")
    refute has_element?(view, "#host-memory-health", "Last error")
  end

  test "disabled memory health says disabled", %{conn: conn} do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "disabled-memory-host"})
    :ok = AgentManage.register_connection(host, token, self(), %{})
    :ok = AgentManage.update_runtime(host.id, %{"memory" => %{"status" => "disabled"}})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/sync")
    assert has_element?(view, "#host-memory-health", "Local memory is disabled")
  end

  test "legacy detail path redirects to overview tab", %{conn: conn} do
    assert {:ok, host} = Hosts.create_agent(%{"name" => "legacy-host"})
    expected_path = "/system/host-agents/#{host.id}/overview"

    assert {:error, {:live_redirect, %{to: ^expected_path}}} =
             live(conn, "/system/host-agents/#{host.id}")
  end

  test "detail page manages overview auth config plugin desired sync and danger tabs", %{
    conn: conn
  } do
    assert {:ok, host, auth_token, _token} = Hosts.create_agent_with_token(%{"name" => "t430"})

    assert :ok =
             AgentManage.register_connection(host, auth_token, self(), %{
               connect_ip: "198.51.100.4",
               connect_ip_source: "x-forwarded-for"
             })

    assert :ok =
             AgentManage.report_config(host.id, %{
               "agent" => %{
                 "host_id" => host.id,
                 "machine_name" => "t430",
                 "hub_url" => "http://10.100.10.28:4220",
                 "token" => "REDACTED",
                 "http_port" => 4222
               },
               "memory" => %{"enabled" => true, "sync_batch_size" => 50},
               "telemetry" => %{"enabled" => true, "dir" => "/tmp/telemetry"},
               "targets" => [%{"name" => "agents", "path" => "/tmp/skills"}]
             })

    {:ok, view, html} = live(conn, "/system/host-agents/#{host.id}/overview")

    assert html =~ "t430"
    assert html =~ "198.51.100.4"
    assert has_element?(view, "#agent-tab-overview")
    refute has_element?(view, "#agent-tab-setup")
    assert has_element?(view, "#agent-tab-auth")
    assert has_element?(view, "#agent-tab-config")
    assert has_element?(view, "#agent-tab-plugin")
    assert has_element?(view, "#agent-tab-desired")
    assert has_element?(view, "#agent-tab-sync")
    assert has_element?(view, "#agent-tab-danger")
    assert html =~ ~s(href="/system/host-agents/#{host.id}/config")

    html =
      view
      |> element("#agent-tab-auth")
      |> render_click()

    assert html =~ "t430 token"

    html =
      view
      |> element("#reveal-token-#{auth_token.id}")
      |> render_click()

    assert html =~ "bha_"

    html =
      view
      |> element("#agent-tab-config")
      |> render_click()

    assert html =~ "Setup Example"
    assert html =~ "host_id: #{host.id}"
    assert html =~ "token: REPLACE_WITH_AUTH_TOKEN"
    assert html =~ "http_bind: 127.0.0.1"
    assert html =~ "memory:"
    assert html =~ "telemetry:"
    assert html =~ "db_path: ~/.local/share/backplane/host_agent/memory/host_agent_memory.db"
    assert has_element?(view, "#setup-example-yaml code.language-yaml")
    assert html =~ "Reported Config"
    assert html =~ "hub_url: http://10.100.10.28:4220"
    assert html =~ "token: REDACTED"
    assert html =~ "sync_batch_size: 50"
    assert html =~ "/tmp/skills"
    assert has_element?(view, "#reported-config-yaml code.language-yaml")
    refute has_element?(view, "#host-config-targets-table")
    refute html =~ "Raw Config JSON"

    html =
      view
      |> element("#agent-tab-plugin")
      |> render_click()

    assert html =~ "Packaged Plugins"
    assert html =~ "Backplane Memory"
    assert html =~ "Hermes"
    assert html =~ "OpenClaw"
    assert html =~ "host_agent::install_plugin"
    assert html =~ "http://127.0.0.1:4222/memory/t430/mcp"
    refute html =~ "/memory/#{host.id}/mcp"

    for runtime <- ~w(claude_code codex cursor hermes openclaw) do
      assert has_element?(view, "#install-plugin-#{runtime}")
      assert has_element?(view, "#remove-plugin-#{runtime}")
    end

    assert html =~ "Claude Code"
    assert html =~ "Cursor"
    assert html =~ "~/.cursor/hooks.json + ~/.cursor/mcp.json"

    html =
      view
      |> element("#agent-tab-desired")
      |> render_click()

    assert html =~ "Desired State"
    assert html =~ host.id
    assert html =~ "mcp_servers"

    html =
      view
      |> element("#agent-tab-sync")
      |> render_click()

    assert html =~ "Desired Servers"
    assert html =~ "Desired Skills"

    html =
      view
      |> element("#agent-tab-danger")
      |> render_click()

    assert html =~ "Delete Agent"
    assert has_element?(view, "#open-delete-agent-modal")
    refute has_element?(view, "#delete-agent-modal")
    refute html =~ "Disconnect"
  end

  test "installing a plugin shows next steps from the host agent", %{conn: conn} do
    assert {:ok, host, _auth_token, _token} = Hosts.create_agent_with_token(%{"name" => "steps"})

    assert :ok =
             AgentManage.report_config(host.id, %{
               "agent" => %{"host_id" => host.id, "machine_name" => "steps", "http_port" => 4222}
             })

    previous = Application.get_env(:backplane_skills, :host_agent_plugin_http_options)

    Application.put_env(:backplane_skills, :host_agent_plugin_http_options,
      adapter: {HTTP.Test, __MODULE__}
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:backplane_skills, :host_agent_plugin_http_options, previous),
        else: Application.delete_env(:backplane_skills, :host_agent_plugin_http_options)
    end)

    HTTP.Test.stub(__MODULE__, fn _request ->
      status = %{
        "plugin" => "memory",
        "name" => "Backplane Memory",
        "runtime" => "claude_code",
        "installed" => true,
        "valid" => true,
        "next_steps" => ["claude plugin marketplace add /d/plugins/claude"]
      }

      HTTP.Test.json(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "result" => %{
          "isError" => false,
          "content" => [%{"type" => "text", "text" => Formata.JSON.encode!(status)}]
        }
      })
    end)

    {:ok, view, _html} = live(conn, "/system/host-agents/#{host.id}/plugin")

    html =
      view
      |> form("#install-plugin-claude_code")
      |> render_submit()

    assert html =~ "claude plugin marketplace add /d/plugins/claude"
  end

  test "delete agent requires typing the agent name and revokes tokens", %{conn: conn} do
    assert {:ok, host, auth_token, token} =
             Hosts.create_agent_with_token(%{"name" => "delete-me"})

    {:ok, view, _html} = live(conn, "/system/host-agents/#{host.id}/overview")

    view
    |> element("#agent-tab-danger")
    |> render_click()

    html =
      view
      |> element("#open-delete-agent-modal")
      |> render_click()

    assert html =~ "delete-agent-modal"
    assert html =~ "Type"

    html =
      view
      |> form("#delete-agent-form", %{"delete" => %{"confirmation" => "wrong"}})
      |> render_submit()

    assert html =~ "Type the agent name to confirm"
    assert html =~ "delete-agent-modal"
    assert Hosts.get_host(host.id)
    assert Hosts.get_auth_token(auth_token.id)

    assert {:ok, _verified_host, _verified_token} = Hosts.verify_token(token)

    assert {:error, {:live_redirect, %{to: "/system/host-agents"}}} =
             view
             |> form("#delete-agent-form", %{"delete" => %{"confirmation" => "delete-me"}})
             |> render_submit()

    refute Hosts.get_host(host.id)
    refute Hosts.get_auth_token(auth_token.id)
    assert :error = Hosts.verify_token(token)
  end
end
