defmodule Backplane.Admin.PluginsLiveTest do
  use Backplane.Admin.LiveCase, async: false
  alias Backplane.Plugins
  alias Backplane.PluginProtocol.Archive

  defp package(content \\ "original") do
    %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "$schema" => "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
          "name" => "ui-plugin"
        }),
      "assets/data.txt" => content
    }
  end

  defp release do
    {:ok, release} = Plugins.import_files(package())
    release
  end

  defp marketplace_form(view, params) do
    form(view, "#plugin-marketplace-form", %{"marketplace" => params})
  end

  defp open_craft(view, conn, selector \\ "#add-plugin", path \\ "/plugins/craft/new") do
    {:ok, editor, _} = view |> element(selector) |> render_click() |> follow_redirect(conn, path)
    editor
  end

  test "Plugins navigation shows complete catalog and independent management sections", %{
    conn: conn
  } do
    release = release()
    {:ok, view, html} = live(conn, "/plugins")
    assert has_element?(view, "#plugin-catalog tbody a", "ui-plugin")
    assert has_element?(view, "#plugin-catalog tbody td", "local")
    refute html =~ "id=\"add-plugin\""
    refute html =~ "plugin-upload-form"
    refute html =~ "plugin-compose-form"
    assert html =~ "/plugins/marketplace"
    assert html =~ "/plugins/craft"
    assert html =~ "/plugins/upstreams"
    refute html =~ "/plugins/releases"
    refute html =~ "/plugins/distribution"
    assert html =~ "/plugins/#{release.plugin_id}"
    refute html =~ "#{release.artifact}"
  end

  test "upstream plugin labels follow the source name and disappear when their source is deleted",
       %{conn: conn} do
    {:ok, source} =
      Plugins.create_source(%{name: "OpenAI Plugins", url: "https://github.com/openai/plugins"})

    identity = "source:#{source.id}/ui-plugin"

    {:ok, release} =
      Plugins.import_files(package(), %{
        source_id: source.id,
        publisher: source.name,
        identity: identity
      })

    path = "/plugins/#{release.plugin_id}"
    link = "#plugin-catalog a[href='#{path}']"
    {:ok, catalog, _} = live(conn, "/plugins")
    assert has_element?(catalog, link, "ui-plugin")
    assert has_element?(catalog, "#plugin-catalog tbody td", "OpenAI Plugins")
    refute has_element?(catalog, link, identity)

    {:ok, renamed} = Plugins.update_source(source, %{name: "Team Plugins"})
    {:ok, catalog, _} = live(conn, "/plugins")
    assert has_element?(catalog, "#plugin-catalog tbody td", "Team Plugins")
    {:ok, details, _} = live(conn, path)
    assert has_element?(details, "h1", "Team Plugins/ui-plugin")
    assert has_element?(details, "#plugin-release-#{release.id}")

    {:ok, _} = Plugins.delete_source(renamed)
    {:ok, catalog, _} = live(conn, "/plugins")
    refute has_element?(catalog, link)
  end

  test "Craft lists local plugins and excludes imports even after their upstream is deleted",
       %{conn: conn} do
    local = release()

    {:ok, source} =
      Plugins.create_source(%{name: "Partner", url: "https://github.com/partner/plugins"})

    {:ok, imported} =
      Plugins.import_files(package(), %{
        source_id: source.id,
        publisher: source.name,
        identity: "source:#{source.id}/ui-plugin"
      })

    {:ok, catalog, _} = live(conn, "/plugins")

    for plugin_id <- [local.plugin_id, imported.plugin_id] do
      assert has_element?(catalog, "#plugin-catalog a[href='/plugins/#{plugin_id}']")
    end

    {:ok, craft, _} = live(conn, "/plugins/craft")

    assert has_element?(
             craft,
             "#craft-plugins a[href='/plugins/#{local.plugin_id}']",
             "ui-plugin"
           )

    refute has_element?(craft, "#craft-plugins a[href='/plugins/#{imported.plugin_id}']")
    refute has_element?(craft, "#craft-version-#{imported.plugin_id}")

    {:ok, _} = Plugins.delete_source(source)
    {:ok, craft, _} = live(conn, "/plugins/craft")
    refute has_element?(craft, "#craft-plugins a[href='/plugins/#{imported.plugin_id}']")
    refute has_element?(craft, "#craft-version-#{imported.plugin_id}")
  end

  test "Craft creates a new candidate from the latest local version and retains marketplace pins",
       %{conn: conn} do
    pinned = release()
    {:ok, _} = Backplane.Plugins.Marketplaces.create(%{slug: "team", release_ids: [pinned.id]})

    files =
      Map.update!(package("latest content"), "plugin.json", fn json ->
        json
        |> Formata.JSON.decode!()
        |> Map.merge(%{"version" => "2.0.0", "description" => "Latest description"})
        |> Formata.JSON.encode!()
      end)

    {:ok, base} = Plugins.import_files(files)
    {:ok, view, _} = live(conn, "/plugins/craft")
    action = "#craft-version-#{base.plugin_id}"
    path = "/plugins/craft/#{base.plugin_id}/versions/new"
    view = open_craft(view, conn, action, path)

    assert has_element?(
             view,
             "#plugin-compose-form input[name='compose[version]'][value='2.0.0']"
           )

    assert has_element?(
             view,
             "#plugin-compose-form input[name='compose[description]'][value='Latest description']"
           )

    {:ok, list, _} =
      view
      |> element("#cancel-plugin-craft")
      |> render_click()
      |> follow_redirect(conn, "/plugins/craft")

    refute has_element?(list, "#plugin-compose-form")
    assert Enum.map(Plugins.list_releases(base.plugin_id), & &1.id) == [base.id, pinned.id]

    view = open_craft(list, conn, action, path)

    {:ok, list, _} =
      view
      |> form("#plugin-compose-form", %{
        "compose" => %{"version" => "3.0.0", "description" => "Revised description"}
      })
      |> render_submit()
      |> follow_redirect(conn, "/plugins/craft")

    assert has_element?(list, "#craft-plugins", "ui-plugin")
    [candidate, previous, original] = Plugins.list_releases(base.plugin_id)
    assert candidate.manifest["version"] == "3.0.0"
    assert candidate.manifest["description"] == "Revised description"
    refute candidate.published_at
    assert {:ok, %{"assets/data.txt" => "latest content"}} = Archive.unpack(candidate.artifact)
    assert previous.id == base.id
    assert previous.artifact == base.artifact
    assert original.id == pinned.id
    assert {:ok, [%{release_id: selected}]} = Backplane.Plugins.Marketplaces.catalog("team")
    assert selected == pinned.id
  end

  test "uploads a full archive as a candidate without publishing it", %{conn: conn} do
    {:ok, view, _} = live(conn, "/plugins/craft")
    view = open_craft(view, conn)
    view |> element("#import-plugin-mode") |> render_click()
    assert has_element?(view, "#plugin-upload-form input[type=file][data-phx-auto-upload]")
    assert has_element?(view, "#plugin-upload-form button[type=submit][disabled]")
    {:ok, bytes} = Archive.pack(package())

    upload =
      file_input(view, "#plugin-upload-form", :archive, [
        %{name: "plugin.tar.gz", content: bytes, type: "application/gzip"}
      ])

    assert render_upload(upload, "plugin.tar.gz") =~ "plugin.tar.gz"

    {:ok, view, _} =
      view
      |> form("#plugin-upload-form")
      |> render_submit()
      |> follow_redirect(conn, "/plugins/craft")

    assert has_element?(view, "#craft-plugins", "ui-plugin")
    assert has_element?(view, "#craft-plugins", "local")
    assert Plugins.catalog().data == []
    [plugin] = Plugins.list_plugins()
    [release] = Plugins.list_releases(plugin.id)
    assert {:ok, files} = Archive.unpack(release.artifact)
    assert files["assets/data.txt"] == "original"
  end

  test "composes a candidate with valid default MCP declarations", %{conn: conn} do
    {:ok, view, _} = live(conn, "/plugins/craft")
    view = open_craft(view, conn)
    manifest = package()["plugin.json"]

    {:ok, view, _} =
      view
      |> form("#plugin-compose-form", %{"compose" => %{"manifest" => manifest}})
      |> render_submit()
      |> follow_redirect(conn, "/plugins/craft")

    assert has_element?(view, "#craft-plugins", "ui-plugin")
    assert has_element?(view, "#craft-plugins", "local")
    assert Plugins.catalog().data == []
    [plugin] = Plugins.list_plugins()
    [release] = Plugins.list_releases(plugin.id)
    refute Enum.any?(release.diagnostics, &(&1["code"] == "invalid_mcp_config"))
    assert {:ok, files} = Archive.unpack(release.artifact)

    assert Formata.JSON.decode!(files["mcp.json"]) == %{
             "$schema" => "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json",
             "mcpServers" => %{}
           }
  end

  test "source CRUD preserves policies and reports asynchronous sync failure", %{conn: conn} do
    {:ok, view, _} = live(conn, "/plugins/upstreams")
    view |> element("#add-plugin-source") |> render_click()
    refute has_element?(view, "[name='source[enabled]']")

    view
    |> form("#plugin-source-form", %{
      "source" => %{
        "name" => "Example source",
        "url" => "invalid-source",
        "ref" => "main",
        "kind" => "plugin",
        "interval_seconds" => "600",
        "priority" => "17",
        "auto_publish" => "false"
      }
    })
    |> render_submit()

    [source] = Plugins.list_sources()
    assert source.interval_seconds == 600
    assert source.priority == 17
    assert source.enabled
    refute has_element?(view, "#plugin-modal")
    view |> element("#toggle-source-#{source.id}") |> render_click()
    refute Plugins.get_source(source.id).enabled
    assert has_element?(view, "#sync-source-#{source.id}[disabled]")
    view |> element("#toggle-source-#{source.id}") |> render_click()
    view |> element("#plugin-source-#{source.id} [phx-click=sync-source]") |> render_click()
    assert render_async(view) =~ "invalid_github_url"
    assert Plugins.get_source(source.id).status == "failed"
    view |> element("#edit-source-#{source.id}") |> render_click()

    view
    |> form("#plugin-source-form", %{"source" => %{"name" => "Renamed source", "priority" => "0"}})
    |> render_submit()

    assert Plugins.get_source(source.id).name == "Renamed source"
    assert Plugins.get_source(source.id).enabled
    assert Plugins.get_source(source.id).priority == 0
    view |> element("#delete-source-#{source.id}-confirm") |> render_click()
    assert Plugins.list_sources() == []
  end

  test "editing a source removed by another view keeps input and explains its removal", %{
    conn: conn
  } do
    {:ok, source} = Plugins.create_source(%{name: "Original source", url: "invalid-source"})
    {:ok, view, _} = live(conn, "/plugins/upstreams")
    view |> element("#edit-source-#{source.id}") |> render_click()
    {:ok, _} = Plugins.delete_source(source)

    view
    |> form("#plugin-source-form", %{"source" => %{"name" => "Updated source"}})
    |> render_submit()

    assert has_element?(view, "#plugin-form-error", "This source was removed")

    assert has_element?(
             view,
             "#plugin-source-form input[name='source[name]'][value='Updated source']"
           )

    assert Plugins.list_sources() == []
  end

  test "publishes a candidate and rolls channel selection back without deleting releases", %{
    conn: conn
  } do
    first = release()
    {:ok, second} = Plugins.import_files(package("updated"))
    {:ok, view, _} = live(conn, "/plugins/#{first.plugin_id}")

    view
    |> form("#plugin-global-channel-form", %{"release" => %{"id" => first.id}})
    |> render_submit()

    assert {:ok, selected} = Plugins.resolve(first.plugin_id)
    assert selected.release_id == first.id

    view
    |> form("#plugin-global-channel-form", %{"release" => %{"id" => second.id}})
    |> render_submit()

    assert {:ok, selected} = Plugins.resolve(first.plugin_id)
    assert selected.release_id == second.id

    view
    |> form("#plugin-global-channel-form", %{"release" => %{"id" => first.id}})
    |> render_submit()

    assert {:ok, selected} = Plugins.resolve(first.plugin_id)
    assert selected.release_id == first.id
    assert {:ok, _} = Plugins.artifact(first.plugin_id, second.id)
  end

  test "plugin details limit release history and global channel management to the selected plugin",
       %{conn: conn} do
    first = release()
    {:ok, second} = Plugins.import_files(package(), %{publisher: "another"})
    {:ok, view, _} = live(conn, "/plugins/#{first.plugin_id}")
    assert has_element?(view, "#plugin-release-#{first.id}")
    refute has_element?(view, "#plugin-release-#{second.id}")
    assert has_element?(view, "details#plugin-global-channels summary", "Manage global channels")
    refute has_element?(view, "#plugin-global-channels[open]")

    assert has_element?(
             view,
             "#plugin-global-channels #plugin-global-channel-form option[value='#{first.id}']"
           )

    refute has_element?(view, "#plugin-global-channel-form option[value='#{second.id}']")

    render_submit(view, "publish", %{"release" => %{"id" => second.id, "channel" => "stable"}})
    refute Plugins.get_release(second.id).published_at
    assert {:error, :not_found} = Plugins.resolve(second.plugin_id)
  end

  test "release history separates package validation, client support and actual reports", %{
    conn: conn
  } do
    {:ok, release} = Plugins.import_files(Map.put(package(), "mcp.json", "{}"))
    {:ok, _} = Plugins.publish_release(release.id)
    {:ok, installation} = Plugins.set_desired("consumer:reported", release.plugin_id, release.id)

    {:ok, _} =
      Plugins.report_installation(installation.id, %{
        actual_release_id: release.id,
        status: "partial",
        components: %{"skill" => "ready", "mcp" => "authentication_required"}
      })

    {:ok, view, _} = live(conn, "/plugins/#{release.plugin_id}")
    assert has_element?(view, "details#plugin-validation-#{release.id}", "invalid_mcp_config")
    refute has_element?(view, "#plugin-validation-#{release.id}[open]")
    assert has_element?(view, "#plugin-client-support", "Portable skills and MCP supported")

    assert has_element?(
             view,
             "#plugin-client-support",
             "Proprietary extensions are not implemented"
           )

    assert has_element?(
             view,
             "#plugin-client-support",
             "support for all extensions is not established"
           )

    assert has_element?(view, "#plugin-client-support", "sample skill and stdio MCP verified")

    for client <- ["Sigma", "Synapsis"] do
      assert has_element?(view, "#plugin-client-support tr", "#{client} Settings → Plugins")
    end

    assert has_element?(view, "#plugin-actual-state-#{release.id}", "consumer:reported")
    assert has_element?(view, "#plugin-actual-state-#{release.id}", "authentication_required")
  end

  test "composes hosted MCP from named choices without embedding client credentials", %{
    conn: conn
  } do
    {:ok, endpoint} =
      Backplane.Endpoints.create(%{
        name: "plugin-tools",
        mcp_enabled: true,
        mcp_prefixes: ["day"]
      })

    {:ok, view, _} = live(conn, "/plugins/craft")
    view = open_craft(view, conn)

    assert has_element?(
             view,
             "#plugin-mcp-endpoints input[type=checkbox][value='#{endpoint.name}']"
           )

    view
    |> form("#plugin-compose-form", %{
      "compose" => %{
        "name" => "hosted-tools",
        "description" => "Our tools",
        "version" => "1.0.0",
        "mcp_endpoints" => [endpoint.name],
        "mcp" =>
          Formata.JSON.encode!(%{
            "$schema" => "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json",
            "mcpServers" => %{
              "custom-tools" => %{"type" => "stdio", "command" => "example-mcp", "args" => []}
            }
          })
      }
    })
    |> render_submit()

    assert_redirect(view, "/plugins/craft")
    [plugin] = Plugins.list_plugins()
    [release] = Plugins.list_releases(plugin.id)
    assert {:ok, files} = Archive.unpack(release.artifact)
    assert files["mcp.json"] =~ "/endpoints/plugin-tools/mcp"
    refute files["mcp.json"] =~ "Authorization"
    assert files["mcp.json"] =~ "custom-tools"
    assert release.manifest["name"] == "hosted-tools"
    assert release.manifest["version"] == "1.0.0"
  end

  test "composition validation keeps values and cancel discards them", %{conn: conn} do
    {:ok, view, _} = live(conn, "/plugins/craft")
    view = open_craft(view, conn)

    view
    |> form("#plugin-compose-form", %{
      "compose" => %{"name" => "Invalid name"}
    })
    |> render_submit()

    assert has_element?(view, "#plugin-form-error")
    assert has_element?(view, "input[name='compose[name]'][value='Invalid name']")
    assert Plugins.list_plugins() == []

    {:ok, list, _} =
      view
      |> element("#cancel-plugin-craft")
      |> render_click()
      |> follow_redirect(conn, "/plugins/craft")

    view = open_craft(list, conn)
    refute has_element?(view, "#plugin-form-error")
    refute has_element?(view, "input[value='Invalid name']")
  end

  test "Marketplace enables a candidate immediately and lists plugins without versions", %{
    conn: conn
  } do
    candidate = release()

    versionless =
      Backplane.Repo.insert!(%Backplane.Plugins.Plugin{
        identity: "local/empty-plugin",
        publisher: "local",
        name: "empty-plugin"
      })

    {:ok, view, _} = live(conn, "/plugins/marketplace")

    {:ok, view, _} =
      view
      |> element("#configure-marketplace")
      |> render_click()
      |> follow_redirect(conn, "/plugins/marketplace/backplane/edit")

    assert has_element?(view, "table#marketplace-plugins tr", "ui-plugin")
    assert has_element?(view, "table#marketplace-plugins tr", "empty-plugin")
    refute has_element?(view, "#marketplace-enable-#{candidate.plugin_id}[disabled]")
    assert has_element?(view, "#marketplace-enable-#{versionless.id}[disabled]")

    assert has_element?(
             view,
             "#marketplace-plugins a[href='/plugins/#{versionless.id}']",
             "View plugin"
           )

    checked = %{"enabled_plugins" => [candidate.plugin_id]}
    view |> marketplace_form(checked) |> render_change()

    assert has_element?(
             view,
             "#marketplace-release-#{candidate.plugin_id} option[value='#{candidate.id}'][selected]",
             "Candidate"
           )

    assert {:ok, _, _} =
             view
             |> marketplace_form(checked)
             |> render_submit()
             |> follow_redirect(conn, "/plugins/marketplace")

    assert {:ok, [%{release_id: id}]} = Backplane.Plugins.Marketplaces.catalog("backplane")
    assert id == candidate.id
    assert Plugins.catalog().data == []
  end

  test "the Marketplace Plugin header selects eligible visible rows and retains earlier pins", %{
    conn: conn
  } do
    first = release()
    {:ok, _latest} = Plugins.import_files(package("new version"))

    files =
      Map.update!(package(), "plugin.json", &String.replace(&1, "ui-plugin", "partner-tool"))

    {:ok, other} = Plugins.import_files(files)

    empty =
      Backplane.Repo.insert!(%Backplane.Plugins.Plugin{
        identity: "local/empty",
        publisher: "local",
        name: "empty"
      })

    {:ok, view, _} = live(conn, "/plugins/marketplace/new")
    header = "#marketplace-plugins thead #marketplace-select-all"
    assert has_element?(view, header <> "[aria-checked=false]")
    fields = %{"enabled_plugins" => [first.plugin_id]}
    view |> marketplace_form(fields) |> render_change()
    fields = Map.put(fields, "versions", %{first.plugin_id => first.id})
    view |> marketplace_form(fields) |> render_change()
    assert has_element?(view, header <> "[aria-checked=mixed]")

    render_change(view, "change-marketplace", %{
      "_target" => ["marketplace", "select_all"],
      "marketplace" => Map.put(fields, "select_all", "true")
    })

    assert has_element?(view, header <> "[checked][aria-checked=true]")
    assert has_element?(view, "#marketplace-enable-#{other.plugin_id}[checked]")
    refute has_element?(view, "#marketplace-enable-#{empty.id}[checked]")

    assert has_element?(
             view,
             "#marketplace-release-#{first.plugin_id} option[value='#{first.id}'][selected]"
           )

    refute has_element?(view, "input[name='marketplace[slug]']")
    assert Backplane.Plugins.Marketplaces.backplane!().release_ids == []

    render_change(view, "change-marketplace", %{
      "_target" => ["marketplace", "select_all"],
      "marketplace" => fields
    })

    assert has_element?(view, header <> "[aria-checked=false]")
    refute has_element?(view, "#marketplace-plugins tbody input[checked]")

    view
    |> marketplace_form(%{"enabled_plugins" => [first.plugin_id]})
    |> render_change()

    assert has_element?(
             view,
             "#marketplace-release-#{first.plugin_id} option[value='#{first.id}'][selected]"
           )
  end

  test "marketplace choices, versions and validation survive paging until publication", %{
    conn: conn
  } do
    releases =
      for number <- 1..27 do
        name = "tool-" <> String.pad_leading(to_string(number), 2, "0")
        files = Map.update!(package(), "plugin.json", &String.replace(&1, "ui-plugin", name))
        {:ok, release} = Plugins.import_files(files)
        release
      end

    first = hd(releases)
    last = List.last(releases)
    {:ok, %{"plugin.json" => manifest}} = Archive.unpack(first.artifact)
    {:ok, _newer} = Plugins.import_files(Map.put(package("newer"), "plugin.json", manifest))
    {:ok, view, _} = live(conn, "/plugins/marketplace/new")
    refute has_element?(view, "#marketplace-enable-#{last.plugin_id}")

    render_change(view, "change-marketplace", %{
      "_target" => ["marketplace", "select_all"],
      "marketplace" => %{
        "enabled_plugins" => [""],
        "select_all" => "true"
      }
    })

    assert has_element?(view, "#plugin-marketplace-form [role=status]", "25 selected. 0 outside")
    view |> marketplace_form(%{"versions" => %{first.plugin_id => first.id}}) |> render_change()
    view |> element("#marketplace-pagination button.pagination-next") |> render_click()
    refute has_element?(view, "#marketplace-enable-#{first.plugin_id}")
    refute has_element?(view, "#marketplace-enable-#{last.plugin_id}[checked]")
    assert has_element?(view, "#marketplace-select-all[aria-checked=false]")
    assert has_element?(view, "#plugin-marketplace-form [role=status]", "25 selected. 25 outside")
    # LiveView includes an unused-input marker for the untouched version selector.
    render_change(view, "change-marketplace", %{
      "_target" => ["marketplace", "enabled_plugins"],
      "marketplace" => %{
        "enabled_plugins" => ["", last.plugin_id],
        "versions" => %{last.plugin_id => last.id, "_unused_#{last.plugin_id}" => ""}
      }
    })

    assert has_element?(view, "#plugin-marketplace-form [role=status]", "26 selected")
    assert has_element?(view, "#marketplace-select-all[aria-checked=mixed]")

    render_submit(view, "save-marketplace", %{
      "marketplace" => %{"enabled_plugins" => [first.plugin_id]}
    })

    assert has_element?(view, "#plugin-form-error")
    view |> element("#marketplace-pagination button.pagination-prev") |> render_click()
    assert has_element?(view, "#plugin-form-error")

    assert has_element?(
             view,
             "#marketplace-release-#{first.plugin_id} option[value='#{first.id}'][selected]"
           )

    assert Backplane.Plugins.Marketplaces.backplane!().release_ids == []

    # A submitted page cannot introduce or remove pins from a different page.
    render_submit(view, "save-marketplace", %{
      "marketplace" => %{"enabled_plugins" => [last.plugin_id]}
    })

    assert Backplane.Plugins.Marketplaces.backplane!().release_ids == []
    assert has_element?(view, "#plugin-marketplace-form [role=status]", "26 selected")

    assert {:ok, _, _} =
             view
             |> marketplace_form(%{})
             |> render_submit()
             |> follow_redirect(conn, "/plugins/marketplace")

    [market] = Backplane.Plugins.Marketplaces.list()
    expected = Enum.take(releases, 25) ++ [last]
    assert Enum.sort(market.release_ids) == Enum.sort(Enum.map(expected, & &1.id))
  end

  test "marketplace search finds off-page choices and selects only its visible results", %{
    conn: conn
  } do
    releases =
      for number <- 101..127 do
        name = "tool-#{number}"
        files = Map.update!(package(), "plugin.json", &String.replace(&1, "ui-plugin", name))
        {:ok, release} = Plugins.import_files(files)
        release
      end

    first = hd(releases)
    last = List.last(releases)
    {:ok, view, _} = live(conn, "/plugins/marketplace/backplane/edit")
    assert has_element?(view, "#marketplace-pagination-range", "1–25/27")
    refute has_element?(view, "#marketplace-enable-#{last.plugin_id}")
    view |> marketplace_form(%{"enabled_plugins" => [first.plugin_id]}) |> render_change()
    view |> element("#marketplace-pagination button.pagination-next") |> render_click()

    render_hook(view, "marketplace-search", %{"q" => " Tool-127 "})
    assert has_element?(view, "#marketplace-pagination-range", "1–1/1")
    assert has_element?(view, "#marketplace-enable-#{last.plugin_id}")
    refute has_element?(view, "#marketplace-enable-#{first.plugin_id}")
    assert has_element?(view, "#marketplace-select-all[aria-checked=false]")

    action = %{"_target" => ["marketplace", "select_all"]}
    checked = %{"enabled_plugins" => [""], "select_all" => "true", "visible" => last.plugin_id}
    render_change(view, "change-marketplace", Map.put(action, "marketplace", checked))
    assert has_element?(view, "#marketplace-select-all[aria-checked=true]")
    assert has_element?(view, "#plugin-marketplace-form [role=status]", "2 selected. 1 outside")

    unchecked = Map.delete(checked, "select_all")
    render_change(view, "change-marketplace", Map.put(action, "marketplace", unchecked))
    assert has_element?(view, "#plugin-marketplace-form [role=status]", "1 selected. 1 outside")
    refute has_element?(view, "#marketplace-enable-#{last.plugin_id}[checked]")

    render_hook(view, "marketplace-search", %{"q" => "missing plugin"})
    assert has_element?(view, "#marketplace-pagination-range", "0–0/0")
    assert has_element?(view, "#marketplace-select-all[disabled]")
    render_change(view, "change-marketplace", Map.put(action, "marketplace", checked))
    assert has_element?(view, "#plugin-form-error")
    assert has_element?(view, "#plugin-marketplace-form [role=status]", "1 selected. 1 outside")

    assert {:ok, _, _} =
             view
             |> marketplace_form(%{})
             |> render_submit()
             |> follow_redirect(conn, "/plugins/marketplace")

    assert Backplane.Plugins.Marketplaces.backplane!().release_ids == [first.id]
  end

  test "marketplace selection pins releases and exposes four public agent URLs", %{conn: conn} do
    first = release()
    {:ok, second} = Plugins.import_files(package("updated"))
    {:ok, _} = Plugins.publish_release(first.id)
    {:ok, _} = Plugins.publish_release(second.id)
    {:ok, candidate} = Plugins.import_files(package("draft"))

    {:ok, upstream} =
      Plugins.create_source(%{name: "Partner", url: "https://github.com/example/plugins"})

    files =
      Map.update!(package(), "plugin.json", &String.replace(&1, "ui-plugin", "partner-plugin"))

    {:ok, imported} = Plugins.import_files(files, %{source_id: upstream.id, publisher: "Partner"})
    {:ok, _} = Plugins.publish_release(imported.id)

    {:ok, view, _} = live(conn, "/plugins/marketplace")
    assert has_element?(view, "#configure-marketplace", "Configure marketplace")
    refute has_element?(view, "#add-plugin-source")
    refute has_element?(view, "#builtin-marketplaces-heading")

    {:ok, view, _} =
      view
      |> element("#configure-marketplace")
      |> render_click()
      |> follow_redirect(conn, "/plugins/marketplace/backplane/edit")

    assert has_element?(view, "table#marketplace-plugins th", "Plugin")
    refute has_element?(view, "#plugin-modal")

    for id <- [first.plugin_id, imported.plugin_id] do
      assert has_element?(
               view,
               "#marketplace-plugins #marketplace-enable-#{id}[type=checkbox]"
             )

      refute has_element?(view, "#marketplace-enable-#{id}[checked]")
      refute has_element?(view, "#marketplace-enable-#{id}[disabled]")
      assert has_element?(view, "#marketplace-release-#{id}[disabled]")
    end

    refute has_element?(view, "#plugin-modal input[name='source[url]']")

    checked = %{
      "enabled_plugins" => [first.plugin_id, imported.plugin_id]
    }

    view |> marketplace_form(checked) |> render_change()

    assert has_element?(view, "#marketplace-enable-#{first.plugin_id}[checked]")

    assert has_element?(
             view,
             "#marketplace-release-#{first.plugin_id} option[value='#{candidate.id}'][selected]",
             "Candidate"
           )

    assert has_element?(
             view,
             "#marketplace-release-#{imported.plugin_id} option[value='#{imported.id}'][selected]"
           )

    assert has_element?(
             view,
             "#marketplace-release-#{first.plugin_id} option[value='#{second.id}']",
             "Published"
           )

    assert Backplane.Plugins.Marketplaces.backplane!().release_ids == []

    versions = %{first.plugin_id => candidate.id, imported.plugin_id => imported.id}

    {:ok, view, _} =
      view
      |> marketplace_form(Map.put(checked, "versions", versions))
      |> render_submit()
      |> follow_redirect(conn, "/plugins/marketplace")

    refute has_element?(view, "#plugin-modal")
    [marketplace] = Backplane.Plugins.Marketplaces.list()
    assert Enum.sort(marketplace.release_ids) == Enum.sort([candidate.id, imported.id])
    assert {:ok, %{release_id: current}} = Plugins.resolve(first.plugin_id)
    assert current == second.id

    for suffix <- ["codex.git", "cursor.git", "sigma", "synapsis"] do
      assert render(view) =~ Backplane.WebOrigins.api_url("/marketplaces/backplane/" <> suffix)
    end

    assert has_element?(view, "button[aria-label='Copy Codex URL for backplane']")
    assert render(view) =~ "In Sigma Settings → Plugins"
    assert render(view) =~ "In Synapsis Settings → Plugins"
    {:ok, newer_candidate} = Plugins.import_files(package("newer draft"))

    {:ok, view, _} =
      view
      |> element("#configure-marketplace")
      |> render_click()
      |> follow_redirect(conn, "/plugins/marketplace/backplane/edit")

    refute has_element?(view, "input[name='marketplace[slug]']")
    assert has_element?(view, "#marketplace-enable-#{first.plugin_id}[checked]")
    assert has_element?(view, "#marketplace-enable-#{imported.plugin_id}[checked]")

    assert has_element?(
             view,
             "#marketplace-release-#{first.plugin_id} option[value='#{candidate.id}'][selected]"
           )

    assert has_element?(
             view,
             "#marketplace-release-#{first.plugin_id} option[value='#{newer_candidate.id}']"
           )

    assert has_element?(
             view,
             "#marketplace-release-#{imported.plugin_id} option[value='#{imported.id}'][selected]"
           )

    only_local = %{
      "enabled_plugins" => [first.plugin_id],
      "versions" => %{first.plugin_id => second.id}
    }

    view |> marketplace_form(only_local) |> render_change()
    refute has_element?(view, "#marketplace-enable-#{imported.plugin_id}[checked]")

    {:ok, view, _} =
      view
      |> element("#cancel-marketplace")
      |> render_click()
      |> follow_redirect(conn, "/plugins/marketplace")

    [unchanged] = Backplane.Plugins.Marketplaces.list()
    assert Enum.sort(unchanged.release_ids) == Enum.sort([candidate.id, imported.id])

    {:ok, view, _} =
      view
      |> element("#configure-marketplace")
      |> render_click()
      |> follow_redirect(conn, "/plugins/marketplace/backplane/edit")

    # Browsers can still submit a row's version while unchecking its checkbox.
    {:ok, view, _} =
      view
      |> marketplace_form(put_in(only_local, ["versions", imported.plugin_id], imported.id))
      |> render_submit()
      |> follow_redirect(conn, "/plugins/marketplace")

    [updated] = Backplane.Plugins.Marketplaces.list()
    assert updated.release_ids == [second.id]

    assert {:ok, [%{release_id: selected}]} =
             Backplane.Plugins.Marketplaces.catalog("backplane")

    assert selected == second.id

    {:ok, view, _} =
      view
      |> element("#configure-marketplace")
      |> render_click()
      |> follow_redirect(conn, "/plugins/marketplace/backplane/edit")

    refute has_element?(view, "#marketplace-enable-#{imported.plugin_id}[checked]")
    view |> marketplace_form(%{"enabled_plugins" => [""]}) |> render_change()
    refute has_element?(view, "#marketplace-plugins input[type=checkbox][checked]")

    {:ok, view, _} =
      view
      |> marketplace_form(%{})
      |> render_submit()
      |> follow_redirect(conn, "/plugins/marketplace")

    assert {:ok, []} = Backplane.Plugins.Marketplaces.catalog("backplane")
    refute has_element?(view, "#delete-marketplace-#{marketplace.id}-confirm")
    assert Backplane.Plugins.Marketplaces.backplane!().release_ids == []
    assert {:ok, _} = Plugins.artifact(first.plugin_id, first.id)
  end

  test "a disabled Catalog plugin stays hidden while publishing other choices preserves its pin",
       %{
         conn: conn
       } do
    candidate = release()

    {:ok, _market} =
      Backplane.Plugins.Marketplaces.update(Backplane.Plugins.Marketplaces.backplane!(), %{
        release_ids: [candidate.id]
      })

    {:ok, _} = Plugins.set_enabled(candidate.plugin_id, false)

    files =
      Map.update!(package(), "plugin.json", &String.replace(&1, "ui-plugin", "other-plugin"))

    {:ok, other} = Plugins.import_files(files)
    {:ok, view, _} = live(conn, "/plugins/marketplace/new")
    refute has_element?(view, "#marketplace-enable-#{candidate.plugin_id}")
    assert has_element?(view, "#marketplace-pagination-range", "1–1/1")
    assert Backplane.Plugins.Marketplaces.backplane!().release_ids == [candidate.id]

    view |> marketplace_form(%{"enabled_plugins" => [other.plugin_id]}) |> render_change()

    assert {:ok, _, _} =
             view
             |> marketplace_form(%{})
             |> render_submit()
             |> follow_redirect(conn, "/plugins/marketplace")

    both = Enum.sort([candidate.id, other.id])
    assert Enum.sort(Backplane.Plugins.Marketplaces.backplane!().release_ids) == both
    assert {:ok, [%{release_id: available}]} = Backplane.Plugins.Marketplaces.catalog("backplane")
    assert available == other.id
    {:ok, _} = Plugins.set_enabled(candidate.plugin_id, true)
    assert {:ok, restored} = Backplane.Plugins.Marketplaces.catalog("backplane")
    assert Enum.sort(Enum.map(restored, & &1.release_id)) == both
  end

  test "the marketplace overview shows only the winning source and catalog availability", %{
    conn: conn
  } do
    local = release()

    {:ok, source} =
      Plugins.create_source(%{
        name: "Original",
        url: "https://github.com/example/tools",
        priority: 2
      })

    {:ok, remote} =
      Plugins.import_files(package("preferred"), %{source_id: source.id, publisher: "Original"})

    {:ok, _} = Plugins.update_source(source, %{name: "Renamed upstream"})
    market = Plugins.Marketplaces.backplane!()
    {:ok, _} = Plugins.Marketplaces.update(market, %{release_ids: [local.id, remote.id]})
    {:ok, view, _} = live(conn, "/plugins/marketplace")
    assert has_element?(view, "li", "Renamed upstream")
    refute has_element?(view, "li", String.slice(local.artifact_digest, 0, 12))

    {:ok, editor, _} = live(conn, "/plugins/marketplace/backplane/edit")
    render_hook(editor, "marketplace-search", %{"q" => "renamed upstream"})
    assert has_element?(editor, "#marketplace-pagination-range", "1–1/1")
    assert has_element?(editor, "#marketplace-enable-#{remote.plugin_id}[checked]")

    {:ok, _} = Plugins.set_enabled(remote.plugin_id, false)
    {:ok, view, _} = live(conn, "/plugins/marketplace")
    refute has_element?(view, "li", "Renamed upstream")
    assert has_element?(view, "li", String.slice(local.artifact_digest, 0, 12))
  end

  test "a submitted name cannot create or modify a different marketplace", %{conn: conn} do
    first = release()
    {:ok, second} = Plugins.import_files(package("newer import"))

    {:ok, _} =
      Backplane.Plugins.Marketplaces.create(%{slug: "team", release_ids: [first.id]})

    {:ok, view, _} = live(conn, "/plugins/marketplace/new")
    refute has_element?(view, "input[name='marketplace[slug]']")
    refute has_element?(view, "#marketplace-enable-#{first.plugin_id}[checked]")

    params = %{
      "marketplace" => %{
        "slug" => "team",
        "enabled_plugins" => [first.plugin_id],
        "versions" => %{first.plugin_id => second.id}
      }
    }

    assert {:ok, _, _} =
             view
             |> render_submit("save-marketplace", params)
             |> follow_redirect(conn, "/plugins/marketplace")

    assert [selected] = Backplane.Plugins.Marketplaces.get_by_slug!("backplane").release_ids
    assert selected == second.id
    assert [original] = Backplane.Plugins.Marketplaces.get_by_slug!("team").release_ids
    assert original == first.id
  end

  test "a checked plugin cannot publish a release belonging to a different plugin", %{conn: conn} do
    first = release()
    {:ok, _} = Plugins.publish_release(first.id)
    {:ok, other} = Plugins.import_files(package(), %{publisher: "other-publisher"})
    {:ok, _} = Plugins.publish_release(other.id)
    {:ok, view, _} = live(conn, "/plugins/marketplace")

    {:ok, view, _} =
      view
      |> element("#configure-marketplace")
      |> render_click()
      |> follow_redirect(conn, "/plugins/marketplace/backplane/edit")

    render_submit(view, "save-marketplace", %{
      "marketplace" => %{
        "enabled_plugins" => [first.plugin_id],
        "versions" => %{first.plugin_id => other.id}
      }
    })

    assert has_element?(view, "#plugin-form-error")
    assert Backplane.Plugins.Marketplaces.backplane!().release_ids == []
  end
end
