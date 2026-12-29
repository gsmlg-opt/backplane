defmodule Backplane.Admin.HostAgentsLiveTest do
  use Backplane.Admin.LiveCase

  alias Backplane.Repo
  alias Backplane.Skills.{AgentManage, AgentMcpServers, DesiredState, Hosts, Revision, Skill}

  setup do
    AgentManage.clear()
    on_exit(fn -> AgentManage.clear() end)
  end

  test "chooses a runtime and installs Memory on the host shown on the page", %{conn: conn} do
    {:ok, current, token, _} = Hosts.create_agent_with_token(%{"name" => "current-agent"})
    :ok = AgentManage.register_connection(current, token, self(), %{})
    {:ok, view, _} = live(conn, "/system/host-agents/#{current.id}/plugin")

    assert has_element?(view, "#host-plugin-installations-empty")
    refute has_element?(view, "#host-agent-plugins-table tbody tr[id^='installed-plugin-']")
    view |> element("#open-plugin-install") |> render_click()
    assert has_element?(view, "#host-plugin-install-modal", "Install Backplane Memory")
    assert has_element?(view, "#plugin-install-runtime option[value='codex']", "Codex")
    assert has_element?(view, "#plugin-install-runtime option[value='openclaw']", "OpenClaw")
    assert has_element?(view, "#host-plugin-install-modal button[type=submit][disabled]")
    refute has_element?(view, "#plugin-install-host")

    assert has_element?(
             view,
             "#host-plugin-install-form",
             "Backplane appends the plugin folder name"
           )

    refute_received {:agent_push, "plugin_call", _}
    view |> element("#host-plugin-install-modal button", "Cancel") |> render_click()
    refute has_element?(view, "#host-plugin-install-modal")
    refute_received {:agent_push, "plugin_call", _}

    view |> element("#open-plugin-install") |> render_click()

    view
    |> form("#host-plugin-install-form", install: %{runtime: "codex", directory: ""})
    |> render_change()

    view |> element("#browse-plugin-directories") |> render_click()

    assert_receive {:agent_push, "plugin_call",
                    %{
                      "name" => "host_agent::browse_plugin_directories",
                      "call_id" => browse_id
                    }}

    assert :ok =
             AgentManage.complete_plugin_call(current.id, browse_id, %{
               "ok" => true,
               "result" => %{"directory" => "/home/current", "directories" => ["plugins"]}
             })

    assert render_async(view) =~ "Use this directory"
    view |> element("#plugin-directory-browser button", "Use this directory") |> render_click()
    assert has_element?(view, "#plugin-install-directory[value='/home/current']")

    submit = fn ->
      Task.async(fn ->
        view
        |> form("#host-plugin-install-form",
          install: %{runtime: "codex", directory: "~/custom"}
        )
        |> render_submit()
      end)
    end

    request = submit.()

    assert_receive {:agent_push, "plugin_call",
                    %{
                      "name" => "host_agent::install_plugin_in_directory",
                      "call_id" => install_id,
                      "arguments" => %{"runtime" => "codex", "directory" => "~/custom"}
                    }}

    :ok =
      AgentManage.complete_plugin_call(current.id, install_id, %{
        "ok" => false,
        "error" => ":invalid_install_directory"
      })

    assert Task.await(request) =~ "Choose a directory inside"
    assert has_element?(view, "#plugin-install-directory[value='~/custom']")

    request = submit.()
    assert_receive {:agent_push, "plugin_call", %{"call_id" => install_id}}

    :ok =
      AgentManage.complete_plugin_call(current.id, install_id, %{
        "ok" => true,
        "result" => %{
          "plugin" => "memory",
          "name" => "Backplane Memory",
          "runtime" => "codex",
          "installed" => true,
          "valid" => true,
          "target_path" => "/home/current/custom/codex"
        }
      })

    Task.await(request)
    assert has_element?(view, "p", "Backplane Memory Codex installed")
    refute has_element?(view, "#host-plugin-install-modal")
    assert has_element?(view, "#installed-plugin-codex", "/home/current/custom/codex")
  end

  test "refresh only shows existing Memory installations", %{conn: conn} do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "refresh-memory"})
    :ok = AgentManage.register_connection(host, token, self(), %{})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/plugin")
    assert has_element?(view, "#host-plugin-installations-empty")

    refresh = Task.async(fn -> view |> element("#refresh-plugin-status") |> render_click() end)

    assert_receive {:agent_push, "plugin_call",
                    %{"call_id" => call_id, "name" => "host_agent::list_plugins"}}

    statuses = [
      %{"plugin" => "memory", "runtime" => "codex", "installed" => true, "valid" => true},
      %{"plugin" => "memory", "runtime" => "hermes", "installed" => true, "valid" => false},
      %{"plugin" => "memory", "runtime" => "openclaw", "installed" => false, "valid" => false}
    ]

    :ok =
      AgentManage.complete_plugin_call(host.id, call_id, %{
        "ok" => true,
        "result" => %{"plugins" => statuses}
      })

    Task.await(refresh)
    assert has_element?(view, "#installed-plugin-codex", "Installed")
    assert has_element?(view, "#installed-plugin-hermes", "Invalid")
    refute has_element?(view, "#installed-plugin-openclaw")
    refute has_element?(view, "#host-plugin-installations-empty")
  end

  test "Hermes repair exposes missing files, preserves the page and waits for confirmation", %{
    conn: conn
  } do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "repair-memory"})
    :ok = AgentManage.register_connection(host, token, self(), %{})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/plugin")
    refresh = Task.async(fn -> view |> element("#refresh-plugin-status") |> render_click() end)
    assert_receive {:agent_push, "plugin_call", %{"call_id" => list_id}}

    status = %{
      "plugin" => "memory",
      "name" => "Backplane Memory",
      "runtime" => "hermes",
      "installed" => true,
      "valid" => false,
      "repair_supported" => true,
      "missing_files" => ["capture.py", "/private/secret"],
      "target_path" => "/home/host/.hermes/plugins/backplane-memory"
    }

    :ok =
      AgentManage.complete_plugin_call(host.id, list_id, %{
        "ok" => true,
        "result" => %{"plugins" => [status]}
      })

    Task.await(refresh)

    assert has_element?(view, "#installed-plugin-hermes", "capture.py")
    refute render(view) =~ "/private/secret"
    view |> element("#repair-plugin-hermes") |> render_click()
    assert has_element?(view, "#plugin-repair-pending")
    assert has_element?(view, "#repair-plugin-hermes[disabled]")

    assert_receive {:agent_push, "plugin_call",
                    %{"name" => "host_agent::repair_plugin", "call_id" => repair_id}}

    refute render(view) =~ "Hermes repaired"

    repaired =
      Map.merge(status, %{
        "valid" => true,
        "missing_files" => [],
        "next_steps" => ["Restart Hermes"]
      })

    :ok =
      AgentManage.complete_plugin_call(host.id, repair_id, %{"ok" => true, "result" => repaired})

    render_async(view)
    assert has_element?(view, "#installed-plugin-hermes", "Installed")
    assert has_element?(view, "p", "Hermes repaired")
    assert has_element?(view, "p", "Restart Hermes")
    refute has_element?(view, "#plugin-repair-pending")
  end

  test "legacy Hermes reports show upgrade guidance and cannot invoke repair", %{conn: conn} do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "old-memory"})
    :ok = AgentManage.register_connection(host, token, self(), %{})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/plugin")
    refresh = Task.async(fn -> view |> element("#refresh-plugin-status") |> render_click() end)
    assert_receive {:agent_push, "plugin_call", %{"call_id" => list_id}}
    status = %{"plugin" => "memory", "runtime" => "hermes", "installed" => true, "valid" => false}

    :ok =
      AgentManage.complete_plugin_call(host.id, list_id, %{
        "ok" => true,
        "result" => %{"plugins" => [status]}
      })

    Task.await(refresh)
    assert has_element?(view, "#installed-plugin-hermes", "Update this Host Agent")
    refute has_element?(view, "#repair-plugin-hermes")
    render_click(view, "repair_plugin", %{"runtime" => "hermes"})
    assert has_element?(view, "p", "Update this Host Agent and refresh before repairing")
    refute_receive {:agent_push, "plugin_call", _}
  end

  test "renames the host from the Overview modal", %{conn: conn} do
    {:ok, host} = Hosts.create_agent(%{name: "rename-from-overview"})
    {:ok, _other} = Hosts.create_agent(%{name: "name-already-taken"})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/overview")

    assert has_element?(view, "#host-agent-overview-name", host.name)
    refute has_element?(view, "#agent-name-form")

    view |> element("#edit-host-agent-name") |> render_click()
    assert has_element?(view, "dialog#host-agent-rename-modal #agent-name[value='#{host.name}']")

    view |> form("#agent-name-form", agent: %{name: "name-already-taken"}) |> render_submit()
    assert has_element?(view, "#agent-name[value='name-already-taken'][aria-invalid=true]")
    assert Hosts.get_host(host.id).name == host.name

    view |> element("#host-agent-rename-modal button", "Cancel") |> render_click()
    refute has_element?(view, "#host-agent-rename-modal")
    view |> element("#edit-host-agent-name") |> render_click()
    assert has_element?(view, "#agent-name[value='#{host.name}']")
    view |> form("#agent-name-form", agent: %{name: "renamed-from-overview"}) |> render_submit()

    refute has_element?(view, "#host-agent-rename-modal")
    assert has_element?(view, "#host-agent-overview-name", "renamed-from-overview")
    assert has_element?(view, "h1", "renamed-from-overview")
    assert Hosts.get_host(host.id).name == "renamed-from-overview"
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
    assert has_element?(view, "nav#host-agent-menu #agent-tab-overview[aria-current=page]")
    view |> element("#agent-tab-skills") |> render_click()
    assert_patch(view, path <> "/skills")
    assert has_element?(view, "nav#host-agent-menu #agent-tab-skills[aria-current=page]")
    assert has_element?(view, "#host-installed-skills tr", ~r/existing-local.*Unsynced/s)
    assert has_element?(view, "#host-installed-skills tr", ~r/deployed.*Synced/s)
    assert has_element?(view, "#host-skill-directory-tabs [role=tab]", "/tmp/host-skills")
    refute has_element?(view, "#host-skill-selection")

    view |> element("#host-installed-skills-grid") |> render_hook("filter", %{query: "existing"})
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
    empty = "No skills found in this sync directory."

    assert has_element?(view, table)
    assert has_element?(view, "#host-skill-inventory", ~r/offline/i)
    refute has_element?(view, "#host-skill-inventory", empty)

    :ok = AgentManage.register_connection(host, token, self(), %{})
    directory = %{"path" => "/first", "status" => "available", "skills" => []}

    inventory = %{
      "directories" => [directory],
      "active_directories" => ["/first", "/second"],
      "active_directory" => "/legacy",
      "truncated" => false
    }

    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    assert has_element?(view, table)
    assert has_element?(view, "#host-skill-inventory", empty)
    assert has_element?(view, "#host-skill-directory-tabs [role=tab]", "/first")
    assert has_element?(view, "#host-skill-directory-tabs [role=tab]", "/second")
    refute has_element?(view, "#host-skill-directory-tabs [role=tab]", "/legacy")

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

  test "an explicit empty sync directory list hides other scanned skills", %{conn: conn} do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "no-active-skill-root"})
    :ok = AgentManage.register_connection(host, token, self(), %{})

    inventory = %{
      "active_directories" => [],
      "active_directory" => "/legacy",
      "truncated" => false,
      "directories" => [
        %{
          "path" => "/legacy",
          "status" => "available",
          "skills" => [%{"name" => "outside-sync-roots", "managed" => false}]
        }
      ]
    }

    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/skills")
    refute has_element?(view, "#host-skill-directory-tabs")
    refute has_element?(view, "#host-installed-skills", "outside-sync-roots")
    assert has_element?(view, "#host-skill-active-directory", "No sync directories reported")
  end

  test "directory tabs limit inventory and selection while filters span pages", %{conn: conn} do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "filtered-host-skills"})
    :ok = AgentManage.register_connection(host, token, self(), %{})
    local = for index <- 1..26, do: %{"name" => "entry-#{index}", "managed" => false}

    inventory = %{
      "active_directories" => ["/first", "/second"],
      "directories" => [
        %{"path" => "/first", "status" => "available", "skills" => local},
        %{
          "path" => "/second",
          "status" => "available",
          "skills" => [%{"name" => "entry-1", "managed" => true}]
        },
        %{
          "path" => "/scanned-only",
          "status" => "available",
          "skills" => [%{"name" => "outside", "managed" => false}]
        }
      ],
      "truncated" => false
    }

    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    conn = get(conn, "/system/host-agents/#{host.id}/skills")
    skills = "#host-skills-#{host.id}"
    document = conn |> html_response(200) |> Floki.parse_document!()
    assert [inventory_table] = Floki.find(document, skills <> "[inert] #host-installed-skills")
    assert Floki.text(inventory_table) =~ "entry-1"
    refute Floki.text(inventory_table) =~ "outside"

    {:ok, view, _} = live(conn)
    assert has_element?(view, skills <> ":not([inert]) #host-skill-select-page")

    assert has_element?(
             view,
             "#host-skill-directory-tabs [role=tab][aria-selected=true]",
             "/first"
           )

    refute has_element?(view, "#host-skill-directory-tabs [role=tab]", "/scanned-only")
    refute has_element?(view, "#host-installed-skills th", "Directory")
    header = "#host-installed-skills thead tr th:first-child #host-skill-select-page"
    assert has_element?(view, header <> "[aria-checked=false]")
    view |> element("#host-skill-select-page") |> render_click()
    assert has_element?(view, header <> "[aria-checked=true]")
    assert has_element?(view, "#host-skill-inventory-pages-selected", "20 selected")
    view |> element("#host-skill-inventory-pages button.pagination-next") |> render_click()
    refute has_element?(view, "input[phx-value-path='/second']")
    view |> element("input[phx-value-name='entry-21']") |> render_click()
    assert has_element?(view, header <> "[aria-checked=mixed]")
    assert has_element?(view, "#host-skill-inventory-pages-selected", "21 selected")
    assert has_element?(view, "#host-skill-delete-selected[disabled]")
    assert has_element?(view, "#host-skill-upload-selected[disabled]")

    view |> form("#host-skill-inventory-pages-size", page_size: "10") |> render_change()
    assert has_element?(view, "#host-skill-inventory-pages-jumper input[value='1'][max='3']")
    assert has_element?(view, "input[phx-value-name='entry-10'][checked]")
    assert has_element?(view, "#host-skill-inventory-pages-selected", "21 selected")
    refute has_element?(view, "input[phx-value-name='entry-11']")
    view |> form("#host-skill-inventory-pages-jumper", current: "3") |> render_submit()
    assert has_element?(view, "input[phx-value-name='entry-21'][checked]")
    refute has_element?(view, "input[phx-value-name='entry-25'][checked]")

    assert has_element?(view, "#host-skill-inventory-pages-jumper input[value='3']")
    assert has_element?(view, "#host-skill-inventory-pages-selected", "21 selected")
    search = "#host-installed-skills-grid"

    view
    |> element(search)
    |> render_hook("filter", %{status: ["synced", "local"], query: "entry-21"})

    [accepted] =
      view |> render() |> Floki.parse_document!() |> Floki.attribute(search, "data-filter-values")

    assert JSON.decode!(accepted)["status"] == ["synced", "local"]
    assert has_element?(view, "#host-skill-inventory-pages-selected", "1 selected")
    assert has_element?(view, "input[phx-value-name='entry-21'][checked]")

    view
    |> element("#host-skill-directory-tabs [role=tab][data-tab-name='/second']")
    |> render_click()

    assert has_element?(view, "#host-skill-inventory-pages-selected", "0 selected")
    refute has_element?(view, "input[phx-value-path='/first']")
    view |> element(search) |> render_hook("filter", %{status: "synced", query: "/second"})
    refute has_element?(view, "input[phx-value-path='/second']")
    view |> element(search) |> render_hook("filter", %{status: "synced", query: "entry-1"})
    assert has_element?(view, "input[phx-value-path='/second']")
    view |> element("#host-skill-select-page") |> render_click()
    assert has_element?(view, "#host-skill-inventory-pages-selected", "1 selected")
    :ok = AgentManage.disconnect(host.id)
    assert has_element?(view, "#host-skill-inventory", "Connect this Host Agent")
    assert has_element?(view, "#host-skill-upload-selected[disabled]")
    view |> element("#host-skill-clear-selection") |> render_click()
    assert has_element?(view, "#host-skill-inventory-pages-selected", "0 selected")
  end

  test "local quick filter selects every matching page without including managed skills", %{
    conn: conn
  } do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "local-only"})
    :ok = AgentManage.register_connection(host, token, self(), %{skill_actions_supported: true})
    locals = for n <- 1..23, do: %{"name" => "local-#{n}", "managed" => false}
    rows = [%{"name" => "managed", "managed" => true} | locals]

    inventory = %{
      "truncated" => false,
      "active_directories" => ["/root"],
      "directories" => [%{"path" => "/root", "status" => "available", "skills" => rows}]
    }

    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/skills")
    assert has_element?(view, "#host-skills-local", "Unsynced (23)")
    view |> element("#host-skills-local") |> render_click()
    refute has_element?(view, "input[phx-value-name=managed]")
    view |> element("#host-skill-select-all") |> render_click()
    assert has_element?(view, "#host-skill-inventory-pages-selected", "23 selected")
    refute has_element?(view, "#host-skill-upload-selected[disabled]")
    uploaded = %{"name" => "local-1", "managed" => true}

    updated =
      put_in(inventory, ["directories", Access.at(0), "skills"], [
        uploaded | Enum.reject(rows, &(&1["name"] == "local-1"))
      ])

    :ok = AgentManage.report_skill_inventory(host.id, updated, self())
    refute has_element?(view, "input[phx-value-name='local-1']")
    assert has_element?(view, "#host-skills-local", "Unsynced (22)")
    assert has_element?(view, "#host-skill-inventory-pages-selected", "22 selected")
    view |> element("#host-skills-synced") |> render_click()
    assert has_element?(view, "input[phx-value-name='local-1']")
    assert has_element?(view, "input[phx-value-name=managed]")
    assert has_element?(view, "#host-skill-upload-selected[disabled]")
  end

  test "initialization previews all paths, cancellation never deletes and confirmation sends one reset",
       %{conn: conn} do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "initialize"})

    :ok =
      AgentManage.register_connection(host, token, self(), %{
        skill_actions_supported: true,
        skill_controls_supported: true
      })

    revision = String.duplicate("a", 64)

    inventory = %{
      "truncated" => false,
      "reset_revision" => revision,
      "active_directories" => ["/skills"],
      "directories" => [
        %{
          "path" => "/skills",
          "status" => "available",
          "skills" => [%{"name" => "sample", "managed" => false}]
        }
      ]
    }

    refresh = fn ->
      assert_receive {:agent_push, "skill_action_request",
                      %{"operation" => "refresh", "call_id" => id}},
                     1000

      :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
      :ok = AgentManage.complete_skill_action(host.id, id, %{"ok" => true, "result" => %{}})
    end

    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/skills")
    refresh.()
    render_async(view)
    view |> element("#host-skills-synced") |> render_click()

    for attempt <- [:cancel, :confirm] do
      view |> element("#init-host-skills[aria-haspopup=dialog]") |> render_click()
      refresh.()
      render_async(view)
      assert has_element?(view, "#host-skill-reset-modal[phx-remove]", "/skills/sample")
      assert has_element?(view, "#host-skill-reset-modal button[autofocus]", "Cancel")
      refute_received {:agent_push, "skill_action_request", _}

      if attempt == :cancel,
        do: view |> element("#host-skill-reset-modal button", "Cancel") |> render_click()
    end

    view |> element("#confirm-host-skill-reset") |> render_click()
    refresh.()

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "reset", "revision" => ^revision, "call_id" => sync}},
                   1000

    counts = Map.new(~w(installed updated removed unchanged conflicts failed), &{&1, 0})
    :ok = AgentManage.complete_skill_action(host.id, sync, %{"ok" => true, "result" => counts})
    assert render_async(view) =~ "Cloud sync complete."
  end

  test "refresh awaits the first inventory and cloud sync reports conflicts and failures", %{
    conn: conn
  } do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "host-skill-controls"})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/skills")
    refresh = "#host-skill-inventory-pages-refresh"
    sync = "#sync-host-skills"
    result = "#host-skill-control-result"
    assert has_element?(view, refresh <> "[disabled]")
    assert has_element?(view, sync <> "[disabled]")
    :ok = AgentManage.register_connection(host, token, self(), %{})
    assert has_element?(view, "#host-skill-inventory", "Update this Host Agent")
    assert has_element?(view, refresh <> "[disabled]")

    :ok = AgentManage.register_connection(host, token, self(), %{skill_controls_supported: true})

    assert has_element?(
             view,
             "#host-installed-skills-grid [data-grid-toolbar] #refresh-host-skills"
           )

    assert_receive {:agent_push, "skill_action_request",
                    %{"operation" => "refresh", "call_id" => id}},
                   1_000

    assert has_element?(view, refresh <> "[disabled]")
    assert has_element?(view, sync <> "[disabled]")
    refute has_element?(view, result)

    inventory = %{
      "active_directories" => ["/skills"],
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
    assert has_element?(view, "#host-installed-skills th", "Disable model invocation")

    assert has_element?(
             view,
             "#host-installed-skills tbody tr:first-child td:nth-child(2)",
             "manual"
           )

    assert has_element?(view, "#host-installed-skills tbody tr:first-child td:last-child", "Yes")
    assert has_element?(view, "#host-installed-skills tbody tr:last-child td:last-child", "—")
    refute has_element?(view, "#host-installed-skills tbody", "Manual only")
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
    second = %{"path" => "/first", "name" => "z-another"}

    inventory = %{
      "truncated" => false,
      "active_directories" => ["/first"],
      "directories" => [
        %{
          "path" => "/first",
          "status" => "available",
          "skills" => [
            %{"name" => first["name"], "managed" => true},
            %{"name" => second["name"], "managed" => false}
          ]
        }
      ]
    }

    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/skills")

    for action <- ~w(clear-selection upload-selected delete-selected) do
      assert has_element?(
               view,
               "#host-installed-skills-grid [data-grid-toolbar] button#host-skill-#{action}[aria-label][disabled] svg"
             )
    end

    view |> element("#host-skill-select-page") |> render_click()
    view |> element("#host-skill-delete-selected") |> render_click()
    assert has_element?(view, "#host-skill-delete-modal", host.name)
    assert has_element?(view, "#host-skill-delete-modal", "/first/shared")
    assert has_element?(view, "#host-skill-delete-modal", "/first/z-another")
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
                    %{
                      "operation" => "delete",
                      "path" => "/first",
                      "name" => "z-another",
                      "call_id" => id
                    }},
                   1_000

    :ok =
      AgentManage.complete_skill_action(host.id, id, %{"ok" => false, "error" => "unsafe_path"})

    render_async(view)

    assert has_element?(view, "#host-skill-action-result", "Deleted 1.")
    assert has_element?(view, "#host-skill-action-result", "Failed 1.")
    assert has_element?(view, "#host-skill-action-result li", ~r|/first/z-another.*Unsafe path|s)
    refute has_element?(view, "input[phx-value-name='shared']")
    assert has_element?(view, "input[phx-value-name='z-another'][checked]")
    assert has_element?(view, "#host-skill-inventory-pages-selected", "1 selected")

    view |> element("#host-skill-upload-selected") |> render_click()

    assert_receive {:agent_push, "skill_action_request",
                    %{
                      "operation" => "export",
                      "path" => "/first",
                      "name" => "z-another",
                      "call_id" => id
                    }},
                   1_000

    :ok =
      AgentManage.complete_skill_action(host.id, id, %{"ok" => false, "error" => "stale_skill"})

    render_async(view)
    assert has_element?(view, "#host-skill-action-result a[href='/skills/upload']")
    assert has_element?(view, "#host-skill-action-result li", "The skill changed on the host.")
    assert has_element?(view, "#host-skill-inventory-pages-selected", "1 selected")

    assert has_element?(
             view,
             ~s|#host-skill-upload-selected[aria-label="Upload selected skills"]:not([disabled])|
           )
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
    assert has_element?(view, "#host-skill-pagination-selected", "3 selected")

    view |> form("#host-skill-selection", selection: %{mode: "selected"}) |> render_change()
    params = %{mode: "selected", groups: "true", tags: ["mobile"], categories: ["Debugging"]}
    view |> form("#host-skill-selection", selection: params) |> render_change()
    assert has_element?(view, ~s(input[phx-value-id="android"][checked]))
    assert has_element?(view, ~s(input[phx-value-id="ios"][checked]))
    assert has_element?(view, "#host-skill-pagination-selected", "2 selected")
    view |> element(~s(input[phx-value-id="android"])) |> render_click()
    assert has_element?(view, "#host-skill-pagination-selected", "1 selected")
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
    refute has_element?(view, "#host-skill-catalog td[data-label=Skill]", "Manual only")

    assert has_element?(
             view,
             "#host-skill-catalog td[data-label='Model invocation']",
             "Manual only"
           )

    assert has_element?(view, "#host-skill-catalog td[data-label='Model invocation']", "Allowed")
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
    grid = "#host-skill-catalog-grid"
    view |> element(grid) |> render_hook("filter", %{query: "", presence: ["unknown"]})
    assert has_element?(view, row, "Another skill")
    refute has_element?(view, row, "Manual Helper")

    :ok = AgentManage.report_skill_inventory(host.id, %{inventory | "truncated" => false}, self())
    refute has_element?(view, row, "Another skill")

    view
    |> element(grid)
    |> render_hook("filter", %{query: "", presence: ["not_found", "present"]})

    assert has_element?(view, row, ~r/Another skill.*Not found/s)
    assert has_element?(view, row, ~r/Manual Helper.*Present/s)

    view
    |> element("#host-skill-catalog-grid")
    |> render_hook("filter", %{query: "Manual Helper"})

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

  test "the host deployment catalog changes page size and jumps with selections intact", %{
    conn: conn
  } do
    {:ok, host} = Hosts.create_agent(%{name: "paginated-deployment-skill-catalog"})

    for index <- 1..26 do
      suffix = index |> Integer.to_string() |> String.pad_leading(2, "0")
      insert_catalog_skill("paginated-#{suffix}")
    end

    {:ok, view, _html} = live(conn, "/system/host-agents/#{host.id}/skills")
    view |> element("#configure-host-skills") |> render_click()
    view |> form("#host-skill-selection", selection: %{mode: "selected"}) |> render_change()

    size_picker = "#host-skill-pagination-size"
    jumper = "#host-skill-pagination-jumper"
    first_skill = "#host-skill-catalog input[phx-value-id='paginated-01']"
    last_skill = "#host-skill-catalog input[phx-value-id='paginated-26']"

    assert has_element?(view, size_picker <> " option[value='20'][selected]")
    view |> element(first_skill) |> render_click()
    view |> element("#host-skill-pagination button.pagination-next") |> render_click()
    assert has_element?(view, last_skill)
    assert has_element?(view, "#host-skill-pagination-selected", "1 selected")

    view |> form(size_picker, page_size: "10") |> render_change()
    assert has_element?(view, first_skill <> "[checked]")
    refute has_element?(view, last_skill)
    assert has_element?(view, jumper <> " input[value='1'][max='3']")

    view |> form(jumper, current: "3") |> render_submit()
    assert has_element?(view, last_skill)
    refute has_element?(view, first_skill)

    view |> element("#host-skill-catalog-grid") |> render_hook("filter", %{query: "paginated-01"})
    assert has_element?(view, first_skill <> "[checked]")
    refute has_element?(view, last_skill)
    assert has_element?(view, size_picker <> " option[value='10'][selected]")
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

  test "hosted MCP toolbar opens a form with explicit global or multiple host availability", %{
    conn: conn
  } do
    {:ok, first} = Hosts.create_agent(%{name: "first-node"})
    {:ok, second} = Hosts.create_agent(%{name: "second-node"})
    {:ok, view, _} = live(conn, "/mcp/agent")

    assert has_element?(
             view,
             "#host-agent-mcp-grid [data-grid-toolbar] #add-host-mcp[aria-label] svg"
           )

    view |> element("#add-host-mcp") |> render_click()
    assert_patch(view, "/mcp/agent/new")
    assert has_element?(view, "#server-global[checked]")

    attrs = %{name: "Shared", prefix: "shared", url: "http://localhost/mcp", global: false}
    view |> form("#host-mcp-catalog-form", agent_mcp_server: attrs) |> render_change()
    assert has_element?(view, "#host-mcp-catalog-form", "select at least one host")
    ids = [first.id, second.id]

    view
    |> form("#host-mcp-catalog-form", agent_mcp_server: Map.put(attrs, :host_ids, ids))
    |> render_submit()

    assert_patch(view, "/mcp/agent")
    [server] = AgentMcpServers.list()
    assert Enum.sort(server.host_ids) == Enum.sort(ids)
    assert has_element?(view, "#host-agent-mcp-catalog", "first-node")
    assert has_element?(view, "#host-agent-mcp-catalog", "second-node")
    view |> element(~s(a[href="/mcp/agent/#{server.id}/edit"])) |> render_click()
    for id <- ids, do: assert(has_element?(view, "#server-host-#{id}[checked]"))
    view |> form("#host-mcp-catalog-form", agent_mcp_server: %{global: true}) |> render_submit()
    assert_patch(view, "/mcp/agent")
    assert %{global: true, host_ids: []} = AgentMcpServers.get!(server.id)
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
    refute has_element?(catalog, "h2", "Connected Agents")
    assert has_element?(catalog, ~s(a[href="/system/host-agents"]), "Configure host agents")

    path = "/system/host-agents/#{host.id}/mcp"
    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, "#host-mcp-selection .settings-section .settings-row", "Sample MCP")
    assert has_element?(view, "#host-mcp-selection a.settings-row[href='/mcp/agent']")
    refute has_element?(view, "#host-mcp-selection input[type=hidden][name='mcp[selection][]']")
    assert has_element?(view, ~s(input[value="builtin:cdp"][checked]))
    assert has_element?(view, ~s|input[value="#{global.id}"]:not([checked])|)
    refute has_element?(view, ~s(input[value="#{private.id}"]))

    AgentMcpServers.subscribe_reload(host.id)
    refute has_element?(view, "#host-mcp-selection button[type=submit]")

    view
    |> form("#host-mcp-selection", mcp: %{selection: ["builtin:cdp", global.id]})
    |> render_change()

    assert_receive :reload_mcp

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

    render_change(reopened, "save_host_mcp", %{"mcp" => %{"present" => "true"}})
    assert Hosts.get_host(host.id).mcp_selection == []
  end

  test "Proxied bulk actions apply globally and a host can opt out on its MCP page", %{conn: conn} do
    alias Backplane.MCP.HostAgentProxy
    alias Backplane.Registry.ToolRegistry

    key = HostAgentProxy.setting_key()
    cached = :ets.lookup(:backplane_settings, key)
    prefixes = ["proxy_fixture", "other_fixture"]
    ids = Enum.map(prefixes, &("managed:" <> &1))

    on_exit(fn ->
      :ets.delete(:backplane_settings, key)
      :ets.insert(:backplane_settings, cached)
      Enum.each(prefixes, &ToolRegistry.deregister_managed/1)
    end)

    for prefix <- prefixes do
      :ok =
        ToolRegistry.register_managed(prefix, [
          %{name: prefix <> "::echo", description: "Echo", input_schema: %{}, handler: &{:ok, &1}}
        ])
    end

    {:ok, view, _html} = live(conn, "/mcp/agent/proxied")
    assert has_element?(view, "a[aria-current=page]", "Proxied")
    assert has_element?(view, "#proxied-mcp-catalog th", "Source availability")
    row = ~s(tr[id="proxied-managed:proxy_fixture"])
    assert has_element?(view, row <> " td:nth-child(4) [data-grid-value=managed]", "Managed")
    refute has_element?(view, row <> " td:nth-child(4)", "Available")
    assert has_element?(view, row <> " td:nth-child(5)[data-grid-value=true]", "Available")
    assert has_element?(view, row <> " td:nth-child(6)[data-proxied=false]", "Disabled")
    refute has_element?(view, "#proxied-mcp-host")

    for operation <- ~w(enable disable) do
      assert has_element?(
               view,
               "#proxied-mcp-grid [data-grid-toolbar] button##{operation}-proxied-selection[form=proxied-mcp-selection][aria-label][disabled] svg"
             )
    end

    header = "#select-all-proxied-mcp"
    assert has_element?(view, header <> ~s([aria-checked="false"]))

    view |> element(~s(input[value="managed:proxy_fixture"])) |> render_click()
    assert has_element?(view, header <> ~s([aria-checked="mixed"]))
    assert has_element?(view, ~s(#proxied-mcp-grid[data-selected-label="1 selected"]))
    refute has_element?(view, "#enable-proxied-selection[disabled]")
    refute has_element?(view, "#disable-proxied-selection[disabled]")

    view |> element(header) |> render_click()
    assert has_element?(view, header <> ~s([aria-checked="true"][checked]))
    assert has_element?(view, ~s(input[value="managed:other_fixture"][checked]))

    view |> element(header) |> render_click()
    assert has_element?(view, header <> ~s([aria-checked="false"]))
    refute has_element?(view, ~s(input[value="managed:other_fixture"][checked]))
    assert has_element?(view, "#enable-proxied-selection[disabled]")

    for id <- ids, do: view |> element(~s(input[value="#{id}"])) |> render_click()

    view
    |> form("#proxied-mcp-selection")
    |> put_submitter("#enable-proxied-selection")
    |> render_submit()

    for id <- ids do
      assert has_element?(view, ~s(tr[id="proxied-#{id}"] [data-proxied="true"]))
    end

    {:ok, host} = Hosts.create_agent(%{name: "proxied-mcp-host"})
    {:ok, other} = Hosts.create_agent(%{name: "other-proxied-host"})

    {:ok, config, _html} = live(conn, "/system/host-agents/#{host.id}/mcp")

    assert has_element?(
             config,
             ~s|#host-proxied-mcp-selection .settings-row input[value="managed:proxy_fixture"]:not([checked])|
           )

    refute has_element?(
             config,
             "#host-proxied-mcp-selection input[type=hidden][name='proxy[disabled][]']"
           )

    AgentMcpServers.subscribe_reload(host.id)
    refute has_element?(config, "#host-proxied-mcp-selection button[type=submit]")

    config
    |> form("#host-proxied-mcp-selection", proxy: %{disabled: ["managed:proxy_fixture"]})
    |> render_change()

    assert_receive :reload_mcp

    assert Hosts.get_host(host.id).mcp_proxy_disabled == ["managed:proxy_fixture"]
    assert Hosts.get_host(other.id).mcp_proxy_disabled == []
    assert has_element?(config, ~s(input[value="managed:proxy_fixture"][checked]))

    view
    |> form("#proxied-mcp-selection")
    |> put_submitter("#disable-proxied-selection")
    |> render_submit()

    for id <- ids do
      assert has_element?(view, ~s(tr[id="proxied-#{id}"] [data-proxied="false"]))
    end

    assert has_element?(config, ~s(input[value="managed:proxy_fixture"][checked]))
    render_change(config, "save_host_proxy_exceptions", %{"proxy" => %{"present" => "true"}})
    assert Hosts.get_host(host.id).mcp_proxy_disabled == []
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
    assert has_element?(view, "#host-agents-table th:nth-child(7)", "Last Sync")
    assert has_element?(view, "#host-agents-table th:nth-child(8)", "Sync result")
    refute has_element?(view, "#host-agents-table th", "Targets")
    refute has_element?(view, "#host-agents-table td", "agents, commands")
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

    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/config?section=reported")
    assert has_element?(view, "#host-local-settings-report", "2026-10-20T01:00:00Z")
    refute render(view) =~ "secret-not-rendered"
    :ok = AgentManage.disconnect(host.id)
    assert has_element?(view, "#host-report-stale", "stale")
    {:ok, sync, _} = live(conn, "/system/host-agents/#{host.id}/status")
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
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/status")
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

      {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/status")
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
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/status")
    assert has_element?(view, "#host-memory-health", "Local memory store is not running")
    assert has_element?(view, "#host-connection-status", "Last heartbeat")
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

    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/status")
    assert has_element?(view, "#host-memory-failed-error", "invalid: kind is invalid")
    refute has_element?(view, "#host-memory-health", "Last error")
  end

  test "disabled memory health says disabled", %{conn: conn} do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "disabled-memory-host"})
    :ok = AgentManage.register_connection(host, token, self(), %{})
    :ok = AgentManage.update_runtime(host.id, %{"memory" => %{"status" => "disabled"}})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/status")
    assert has_element?(view, "#host-memory-health", "Local memory is disabled")
  end

  test "legacy detail path redirects to overview tab", %{conn: conn} do
    assert {:ok, host} = Hosts.create_agent(%{"name" => "legacy-host"})
    expected_path = "/system/host-agents/#{host.id}/overview"

    assert {:error, {:live_redirect, %{to: ^expected_path}}} =
             live(conn, "/system/host-agents/#{host.id}")
  end

  test "the old sync bookmark opens Status", %{conn: conn} do
    {:ok, host} = Hosts.create_agent(%{name: "status-bookmark"})
    path = "/system/host-agents/#{host.id}/status"

    assert {:error, {:live_redirect, %{to: ^path}}} =
             live(conn, "/system/host-agents/#{host.id}/sync")
  end

  test "the old Desired State bookmark opens its Config tab", %{conn: conn} do
    {:ok, host} = Hosts.create_agent(%{name: "desired-bookmark"})
    path = "/system/host-agents/#{host.id}/config?section=desired"

    assert {:error, {:live_redirect, %{to: ^path}}} =
             live(conn, "/system/host-agents/#{host.id}/desired")
  end

  test "Status follows the host's heartbeat, packaged plugins, skill inventory and MCP reports",
       %{
         conn: conn
       } do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "status-host"})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/status")
    assert has_element?(view, "#host-connection-status", "Offline")
    assert has_element?(view, "#host-channel-rtt", "Unavailable")

    for section <- ~w(plugin skills mcp) do
      assert has_element?(view, "#host-#{section}-status", "Not reported")
    end

    :ok = AgentManage.register_connection(host, token, self())
    assert has_element?(view, "#host-connection-status", "Awaiting heartbeat")

    :ok =
      AgentManage.update_runtime(host.id, %{
        "channel_rtt_ms" => 12,
        "plugins" => [
          %{"plugin" => "memory", "runtime" => "codex", "installed" => true, "valid" => false},
          %{"plugin" => "memory", "runtime" => "cursor", "installed" => false, "valid" => false}
        ],
        "mcp" => %{
          "native" => ["day", "math"],
          "servers" => [
            %{"prefix" => "docs", "status" => "ready", "env" => %{"key" => "omit-from-report"}},
            %{"prefix" => "search", "status" => "failed"}
          ],
          "truncated" => false
        }
      })

    :ok =
      AgentManage.report_skill_inventory(host.id, %{
        "truncated" => true,
        "directories" => [
          %{
            "path" => "/skills",
            "status" => "available",
            "skills" => [
              %{"name" => "from-backplane", "managed" => true},
              %{"name" => "local", "managed" => false}
            ]
          },
          %{"path" => "/private/skills", "status" => "unavailable", "skills" => []}
        ]
      })

    assert has_element?(view, "#host-connection-status", "Received")
    assert has_element?(view, "#host-connection-status time[datetime]")
    assert has_element?(view, "#host-channel-rtt", "12 ms")
    assert has_element?(view, "#host-plugin-status dl > div", ~r/Codex.*Invalid/s)
    assert has_element?(view, "#host-plugin-status dl > div", ~r/Cursor.*Not installed/s)
    assert has_element?(view, "#host-skills-status", "1 managed · 1 local")
    assert has_element?(view, "#host-skills-status", "Unavailable")
    assert has_element?(view, "#host-skills-status", "reporting limit")
    assert has_element?(view, "#host-mcp-status", "day, math")
    assert has_element?(view, "#host-mcp-status dd", ~r/docs.*Ready/s)
    assert has_element?(view, "#host-mcp-status dd", ~r/search.*Failed/s)
    {:ok, entry} = AgentManage.get_agent(host.id)
    refute inspect(entry.runtime.mcp) =~ "omit-from-report"

    :ok = AgentManage.disconnect(host.id)
    assert has_element?(view, "#host-connection-status", "Offline")
    assert has_element?(view, "#host-channel-rtt", "Unavailable")

    for section <- ~w(plugin skills mcp) do
      assert has_element?(view, "#host-#{section}-status", "Last known report")
    end

    :ok = AgentManage.register_connection(host, token, self())
    assert has_element?(view, "#host-connection-status", "Awaiting heartbeat")
    :ok = AgentManage.update_runtime(host.id, %{"channel_rtt_ms" => 0})
    assert has_element?(view, "#host-channel-rtt", "0 ms")
    assert has_element?(view, "#host-plugin-status", "Not reported")
    assert has_element?(view, "#host-mcp-status", "Not reported")
    assert has_element?(view, "#host-skills-status", "Last known report")
  end

  test "a delayed heartbeat is distinct from a disconnected host", %{conn: conn} do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "delayed-host"})
    :ok = AgentManage.register_connection(host, token, self())
    :ok = AgentManage.report_config(host.id, %{"agent" => %{"interval_ms" => 1}})
    :ok = AgentManage.update_runtime(host.id, %{"channel_rtt_ms" => 7})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/status")

    Process.sleep(5)
    send(view.pid, :status_tick)
    assert has_element?(view, "#host-connection-status", "Delayed")
    assert has_element?(view, "#host-channel-rtt", "7 ms")
    assert render(view) =~ "Online"
  end

  test "Auth opens token creation from the empty grid and keeps duplicate errors in the modal", %{
    conn: conn
  } do
    {:ok, host} = Hosts.create_agent(%{name: "token-grid"})
    {:ok, view, _} = live(conn, "/system/host-agents/#{host.id}/auth")
    button = "#agent-auth-grid [data-grid-toolbar] #open-agent-token-modal"
    assert has_element?(view, button <> "[aria-label='Create Token'] svg")
    assert has_element?(view, "#agent-auth-grid[data-show-empty=true]")
    refute has_element?(view, "#create-agent-token-form")

    view |> element(button) |> render_click()
    assert has_element?(view, "#agent-token-modal #token-name[value='token-grid token']")
    view |> element("#agent-token-modal button", "Cancel") |> render_click()
    refute has_element?(view, "#agent-token-modal")
    refute has_element?(view, "#agent-auth-table tbody tr")

    view |> element(button) |> render_click()
    view |> form("#create-agent-token-form", token: %{name: "custom token"}) |> render_submit()
    refute has_element?(view, "#agent-token-modal")
    assert has_element?(view, "#agent-auth-table tbody td", "custom token")

    view |> element(button) |> render_click()
    view |> form("#create-agent-token-form", token: %{name: "custom token"}) |> render_submit()
    assert has_element?(view, "#agent-token-modal", "has already been taken")
    assert has_element?(view, "#token-name[value='custom token']")
    view |> element("#agent-tab-overview") |> render_click()
    view |> element("#agent-tab-auth") |> render_click()
    refute has_element?(view, "#agent-token-modal")
  end

  test "detail page manages overview auth config plugin desired status and danger tabs", %{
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
    refute has_element?(view, "#agent-tab-desired")
    assert has_element?(view, "#agent-tab-status", "Status")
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

    view |> element("#agent-tab-config") |> render_click()
    assert has_element?(view, "#host-config-tab-file[aria-current=page]")
    refute has_element?(view, "#setup-example-yaml")
    refute has_element?(view, "#reported-config-yaml")
    refute has_element?(view, "#host-config-desired-state")

    html = view |> element("#host-config-tab-setup") |> render_click()
    assert_patch(view, "/system/host-agents/#{host.id}/config?section=setup")
    assert html =~ "Setup Example"
    assert html =~ "host_id: #{host.id}"
    assert html =~ "wire_format: etf_v1"
    assert html =~ "token: REPLACE_WITH_AUTH_TOKEN"
    assert html =~ "http_bind: 127.0.0.1"
    assert html =~ "memory:"
    assert html =~ "telemetry:"
    assert html =~ "db_path: ~/.local/share/backplane/host_agent/memory/host_agent_memory.db"
    assert has_element?(view, "#setup-example-yaml code.language-yaml")

    html = view |> element("#host-config-tab-reported") |> render_click()
    refute has_element?(view, "#setup-example-yaml")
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

    assert html =~ "Memory Installations"
    assert has_element?(view, "#open-plugin-install", "Install")
    assert has_element?(view, "#host-plugin-installations-empty")
    refute has_element?(view, "#host-plugin-config-modal")
    refute html =~ "Local MCP Endpoint"

    html = view |> element("#open-plugin-config") |> render_click()
    assert has_element?(view, "dialog#host-plugin-config-modal", "Local MCP Endpoint")
    assert has_element?(view, "dialog#host-plugin-config-modal", "Tool Prefix")
    assert html =~ "host_agent::install_plugin"
    assert html =~ "http://127.0.0.1:4222/memory/t430/mcp"
    refute html =~ "/memory/#{host.id}/mcp"
    render_hook(view, "cancel", %{})
    refute has_element?(view, "#host-plugin-config-modal")

    view |> element("#agent-tab-config") |> render_click()
    view |> element("#host-config-tab-desired") |> render_click()
    assert_patch(view, "/system/host-agents/#{host.id}/config?section=desired")
    assert has_element?(view, "#agent-tab-config[aria-current=page]")
    assert has_element?(view, "#host-config-tab-desired[aria-current=page]")
    refute has_element?(view, "#reported-config-yaml")
    html = render(view)
    assert html =~ "Desired State"
    assert has_element?(view, "#host-config-desired-state code", host.id)
    assert has_element?(view, "#host-config-desired-state code", "mcp_servers")

    html =
      view
      |> element("#agent-tab-status", "Status")
      |> render_click()

    assert_patch(view, "/system/host-agents/#{host.id}/status")
    assert has_element?(view, "#agent-tab-status[aria-current=page]", "Status")
    assert html =~ "Last round-trip latency"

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
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{"name" => "steps"})
    :ok = AgentManage.register_connection(host, token, self(), %{})
    {:ok, view, _html} = live(conn, "/system/host-agents/#{host.id}/plugin")
    view |> element("#open-plugin-install") |> render_click()

    submit =
      Task.async(fn ->
        view
        |> form("#host-plugin-install-form", install: %{runtime: "claude_code", directory: ""})
        |> render_submit()
      end)

    assert_receive {:agent_push, "plugin_call",
                    %{
                      "call_id" => id,
                      "name" => "host_agent::install_plugin",
                      "arguments" => %{"plugin" => "memory", "runtime" => "claude_code"}
                    }}

    :ok =
      AgentManage.complete_plugin_call(host.id, id, %{
        "ok" => true,
        "result" => %{
          "plugin" => "memory",
          "name" => "Backplane Memory",
          "runtime" => "claude_code",
          "installed" => true,
          "valid" => true,
          "target_path" => "/d/plugins/claude",
          "next_steps" => ["claude plugin marketplace add /d/plugins/claude"]
        }
      })

    Task.await(submit)

    assert has_element?(
             view,
             "#installed-plugin-claude_code td:nth-child(4)",
             "/d/plugins/claude"
           )

    refute has_element?(view, "#installed-plugin-claude_code td:nth-child(4)", "marketplace add")

    assert has_element?(
             view,
             "#installed-plugin-claude_code td:nth-child(5) code",
             "claude plugin marketplace add /d/plugins/claude"
           )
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

  test "deployment catalog uses server_page filtering across pages without implicit column filters",
       %{conn: conn} do
    {:ok, host} = Hosts.create_agent(%{name: "server-page-deployment-catalog"})

    for index <- 1..25 do
      suffix = index |> Integer.to_string() |> String.pad_leading(2, "0")
      insert_catalog_skill("deploy-#{suffix}")
    end

    {:ok, view, _html} = live(conn, "/system/host-agents/#{host.id}/skills")
    view |> element("#configure-host-skills") |> render_click()

    grid = "#host-skill-catalog-grid"
    assert_server_page_grid!(view, grid, "query", ["presence"])

    assert has_element?(view, "#host-skill-pagination-range", "1–20/25")
    refute has_element?(view, "#host-skill-catalog tbody", "deploy-25")

    view |> element(grid) |> render_hook("filter", %{query: "deploy-25"})
    assert has_element?(view, "#host-skill-pagination-range", "1–1/1")
    assert has_element?(view, "#host-skill-catalog tbody", "deploy-25")
    refute has_element?(view, "#host-skill-catalog tbody", "deploy-01")
  end

  test "installed skills use server_page filtering and select only visible filtered rows", %{
    conn: conn
  } do
    {:ok, host, token, _} = Hosts.create_agent_with_token(%{name: "server-page-inventory-host"})
    :ok = AgentManage.register_connection(host, token, self(), %{skill_actions_supported: true})

    local =
      for index <- 1..24 do
        suffix = index |> Integer.to_string() |> String.pad_leading(2, "0")
        %{"name" => "inv-#{suffix}", "managed" => false}
      end

    inventory = %{
      "active_directories" => ["/first", "/second"],
      "directories" => [
        %{"path" => "/first", "status" => "available", "skills" => local},
        %{
          "path" => "/second",
          "status" => "available",
          "skills" => [%{"name" => "inv-25", "managed" => true}]
        }
      ],
      "truncated" => false
    }

    :ok = AgentManage.report_skill_inventory(host.id, inventory, self())
    {:ok, view, _html} = live(conn, "/system/host-agents/#{host.id}/skills")

    grid = "#host-installed-skills-grid"
    assert_server_page_grid!(view, grid, "query", ["status"])

    assert has_element?(view, "#host-skill-inventory-pages-range", "1–20/24")
    refute has_element?(view, "#host-installed-skills tbody", "inv-25")

    view |> element("#host-skill-inventory-pages button.pagination-next") |> render_click()
    assert has_element?(view, "#host-installed-skills tbody", "inv-24")
    refute has_element?(view, "#host-installed-skills tbody", "inv-25")

    view
    |> element("#host-skill-directory-tabs [role=tab][data-tab-name='/second']")
    |> render_click()

    assert has_element?(view, "#host-installed-skills tbody", "inv-25")

    view |> element(grid) |> render_hook("filter", %{query: "inv-25"})
    assert has_element?(view, "#host-skill-inventory-pages-range", "1–1/1")
    assert has_element?(view, "#host-skill-inventory-pages [aria-current=page]", "1")
    assert has_element?(view, "#host-installed-skills tbody", "inv-25")
    refute has_element?(view, "#host-installed-skills tbody", "inv-01")

    view |> element(grid) |> render_hook("filter", %{query: ""})
    assert has_element?(view, "#host-skill-inventory-pages-range", "1–1/1")
    assert has_element?(view, "#host-installed-skills tbody", "inv-25")

    view |> element(grid) |> render_hook("filter", %{query: "", status: "synced"})
    assert has_element?(view, "#host-skill-inventory-pages-range", "1–1/1")
    assert has_element?(view, "#host-skill-inventory-pages [aria-current=page]", "1")
    assert has_element?(view, "#host-installed-skills tbody", "inv-25")
    refute has_element?(view, "#host-installed-skills tbody", "inv-01")

    view |> element("#host-skill-select-page") |> render_click()
    assert has_element?(view, "#host-skill-inventory-pages-selected", "1 selected")

    view |> element("#host-skill-delete-selected") |> render_click()
    assert has_element?(view, "#host-skill-delete-modal", "/second/inv-25")
    refute has_element?(view, "#host-skill-delete-modal", "/first/inv-01")

    view |> element("#confirm-host-skill-delete") |> render_click()

    assert_receive {:agent_push, "skill_action_request",
                    %{
                      "operation" => "delete",
                      "path" => "/second",
                      "name" => "inv-25",
                      "call_id" => call_id
                    }},
                   1_000

    :ok =
      AgentManage.complete_skill_action(host.id, call_id, %{
        "ok" => true,
        "result" => %{"removed" => [%{"path" => "/second", "name" => "inv-25"}]}
      })

    render_async(view)
    refute_received {:agent_push, "skill_action_request", _}
    assert has_element?(view, "#host-skill-action-result", "Deleted 1.")
  end
end
