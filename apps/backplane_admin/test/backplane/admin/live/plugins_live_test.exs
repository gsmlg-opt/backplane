defmodule Backplane.Admin.PluginsLiveTest do
  use Backplane.Admin.LiveCase, async: false
  alias Backplane.Plugins
  alias Backplane.Plugins.Presets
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

    render_hook(catalog, "catalog-filter", %{"source" => ["OpenAI Plugins"], "status" => ["true"]})

    refute has_element?(catalog, link)

    render_hook(catalog, "catalog-filter", %{
      "source" => ["Team Plugins", "Other"],
      "status" => ["true", "false"]
    })

    assert has_element?(catalog, link)
    {:ok, details, _} = live(conn, path)
    assert has_element?(details, "h1", "ui-plugin")
    assert has_element?(details, "#plugin-metadata", "Team Plugins")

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
        "interval_seconds" => "7200",
        "priority" => "17",
        "auto_publish" => "false"
      }
    })
    |> render_submit()

    [source] = Plugins.list_sources()
    assert source.interval_seconds == 7200
    assert source.priority == 17
    assert source.enabled
    refute has_element?(view, "#plugin-modal")
    view |> element("#toggle-source-#{source.id}") |> render_click()
    assert has_element?(view, "#availability-impact")
    view |> element("#confirm-impact") |> render_click()
    refute Plugins.get_source(source.id).enabled
    assert has_element?(view, "#sync-source-#{source.id}[disabled]")
    view |> element("#toggle-source-#{source.id}") |> render_click()
    assert has_element?(view, "#availability-impact")
    view |> element("#confirm-impact") |> render_click()
    view |> element("#plugin-source-#{source.id} [phx-click=sync-source]") |> render_click()
    render_async(view, 5_000)
    assert Plugins.get_source(source.id).status == "failed"
    refute has_element?(view, "#plugin-sources pre")
    assert has_element?(view, "#diagnostics-source-#{source.id}[aria-haspopup=dialog]", "1 issue")
    view |> element("#diagnostics-source-#{source.id}") |> render_click()
    assert has_element?(view, "dialog#source-diagnostics-modal", "Invalid Git repository URL")
    assert has_element?(view, "dialog#source-diagnostics-modal", "invalid_git_url")
    assert has_element?(view, "dialog#source-diagnostics-modal", "Source-level sync error")
    assert has_element?(view, "#source-diagnostics-json", "invalid_git_url")
    render_hook(view, "cancel", %{})
    refute has_element?(view, "dialog#source-diagnostics-modal")
    view |> element("#edit-source-#{source.id}") |> render_click()

    view
    |> form("#plugin-source-form", %{"source" => %{"name" => "Renamed source", "priority" => "0"}})
    |> render_submit()

    assert Plugins.get_source(source.id).priority == 17
    view |> element("#confirm-impact") |> render_click()
    assert Plugins.get_source(source.id).name == "Renamed source"
    assert Plugins.get_source(source.id).enabled
    assert Plugins.get_source(source.id).priority == 0
    view |> element("#pause-source-#{source.id}") |> render_click()
    assert Plugins.get_source(source.id).sync_paused
    assert Plugins.get_source(source.id).enabled
    assert has_element?(view, "#sync-source-#{source.id}[disabled]")
    view |> element("#delete-source-#{source.id}") |> render_click()
    assert Plugins.get_source(source.id)
    view |> element("#confirm-impact") |> render_click()
    assert Plugins.list_sources() == []
  end

  test "upstreams diagnostics column opens a dialog with grouped summary and raw JSON", %{
    conn: conn
  } do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    {:ok, partial} =
      Plugins.create_source(%{
        name: "Large Marketplace",
        url: "https://github.com/example/large-marketplace",
        kind: "marketplace"
      })

    diagnostics =
      Enum.map(0..14, fn idx ->
        %{"code" => "sync_failed", "entry" => "entry:#{idx}", "message" => "git_failed:128"}
      end) ++
        [
          %{
            "code" => "sync_failed",
            "entry" => "entry:15",
            "message" => "ambiguous_marketplace_entry"
          }
        ]

    {:ok, partial} =
      Plugins.update_source(partial, %{
        status: "partial",
        source_commit: "abcdef1234567890",
        last_attempt_at: now,
        last_success_at: now,
        diagnostics: diagnostics
      })

    {:ok, clean} =
      Plugins.create_source(%{
        name: "Clean Marketplace",
        url: "https://github.com/example/clean-marketplace",
        kind: "marketplace"
      })

    {:ok, clean} = Plugins.update_source(clean, %{status: "synced", diagnostics: []})

    {:ok, view, _} = live(conn, "/plugins/upstreams")
    refute has_element?(view, "#plugin-sources pre")
    refute has_element?(view, "#diagnostics-source-#{clean.id}")
    assert has_element?(view, "#diagnostics-source-#{partial.id}", "16 issues")

    view |> element("#diagnostics-source-#{partial.id}") |> render_click()

    dialog = "dialog#source-diagnostics-modal"
    assert has_element?(view, dialog, "Large Marketplace diagnostics")
    assert has_element?(view, dialog, "Partial")
    assert has_element?(view, dialog, "16 issues")
    assert has_element?(view, dialog, "abcdef1234567890")
    assert has_element?(view, dialog, "2 issue types")
    assert has_element?(view, dialog, "Git command failed (exit 128)")
    assert has_element?(view, dialog, "15 occurrences")
    assert has_element?(view, dialog, "entry:0")
    assert has_element?(view, dialog, "Show 7 more entries")
    assert has_element?(view, dialog, "Duplicate plugin identifier in marketplace")
    assert has_element?(view, dialog, "entry:15")
    assert has_element?(view, "#source-diagnostics-json", "git_failed:128")
    assert has_element?(view, "#copy-source-diagnostics")

    assert has_element?(
             view,
             dialog <> " button[command=close][commandfor=source-diagnostics-modal]"
           )

    render_hook(view, "cancel", %{})
    refute has_element?(view, dialog)
  end

  test "built-in upstreams share the source table, can be disabled, and cannot be deleted", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, "/plugins/upstreams")
    refute has_element?(view, "#builtin-marketplaces-heading")
    refute has_element?(view, "#configured-marketplaces-heading")
    preset = hd(Presets.list())
    assert has_element?(view, "#plugin-sources td[data-label=Source]", preset.name)
    refute has_element?(view, "#plugin-sources td[data-label=Source]", "Built-in")
    assert has_element?(view, "#plugin-sources td[data-label=Type]", "Built-in")
    render_hook(view, "table-filter", %{"builtin" => ["false"]})
    refute has_element?(view, "#plugin-sources td[data-label=Source]", preset.name)
    render_hook(view, "table-filter", %{"builtin" => ["true"]})
    assert has_element?(view, "#toggle-preset-#{preset.id}")
    refute has_element?(view, "#plugin-source-#{preset.id} [phx-click=delete-source]")

    view |> element("#toggle-preset-#{preset.id}") |> render_click()
    [source] = Plugins.list_sources()
    assert source.name == preset.name
    assert source.url == preset.url
    refute source.enabled
    refute has_element?(view, "#delete-source-#{source.id}")
    assert has_element?(view, "#toggle-source-#{source.id}")

    render_click(view, "delete-source", %{"id" => source.id})
    assert Plugins.get_source(source.id).id == source.id

    assert :sys.get_state(view.pid).socket.assigns.flash["error"] =~
             "Built-in upstreams cannot be deleted."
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

  test "plugin details show included skills, MCP servers and hooks above release metadata", %{
    conn: conn
  } do
    files = %{
      ".claude-plugin/plugin.json" =>
        Formata.JSON.encode!(%{
          "name" => "ui-plugin",
          "version" => "2.15.0",
          "author" => %{"name" => "Design Team"},
          "license" => "MIT"
        }),
      "skills/review-layout/SKILL.md" => """
      ---
      name: review-layout
      description: Review spacing and alignment.
      ---
      Start by checking the grid.
      """,
      ".mcp.json" =>
        Formata.JSON.encode!(%{
          "mcpServers" => %{
            "design-library" => %{
              "command" => "design-mcp",
              "args" => ["--library", "layout"],
              "env" => %{"DESIGN_API_KEY" => "fixture-private-value"}
            },
            "remote-library" => %{
              "type" => "http",
              "url" => "https://design.example.test/mcp",
              "headers" => %{"X-Design-Key" => "fixture-private-header"}
            }
          }
        }),
      "hooks/hooks.json" =>
        Formata.JSON.encode!(%{
          "hooks" => %{
            "PostToolUse" => [
              %{"hooks" => [%{"type" => "command", "command" => "format-layout"}]}
            ]
          }
        })
    }

    {:ok, release} = Plugins.import_files(files)
    {:ok, view, html} = live(conn, "/plugins/#{release.plugin_id}")

    assert has_element?(
             view,
             "header a#back-to-catalog[href='/plugins'][aria-label='Back to catalog'] svg"
           )

    for {name, transport, detail} <- [
          {"design-library", "stdio", "design-mcp --library layout"},
          {"remote-library", "http", "https://design.example.test/mcp"}
        ] do
      server =
        view |> element("#plugin-contents details", name) |> render() |> Floki.parse_fragment!()

      assert server |> Floki.find("summary .badge") |> Floki.text() |> String.trim() == transport
      assert server |> Floki.find("code") |> Floki.text() |> String.trim() == detail
    end

    for text <- [
          "Skills",
          "review-layout",
          "Review spacing and alignment.",
          "MCP servers",
          "design-library",
          "Hooks",
          "PostToolUse"
        ] do
      assert has_element?(view, "#plugin-contents", text)
    end

    for text <- ["2.15.0", "Design Team", "MIT"] do
      assert has_element?(view, "#plugin-metadata", text)
    end

    section_ids =
      html
      |> Floki.parse_document!()
      |> Floki.find("#plugin-contents, #plugin-metadata")
      |> Floki.attribute("id")

    assert section_ids == ["plugin-contents", "plugin-metadata"]

    for removed <- [
          "Version history",
          "Manage global channels",
          "Client support",
          "Actual consumer state"
        ] do
      refute html =~ removed
    end

    refute has_element?(view, "#plugin-global-channel-form")

    for private <- [
          "DESIGN_API_KEY",
          "fixture-private-value",
          "X-Design-Key",
          "fixture-private-header"
        ] do
      refute html =~ private
    end
  end

  test "details use the newest candidate until stable selects another release", %{conn: conn} do
    for name <- ["original-tools", "updated-tools"] do
      files =
        Map.put(package(), "skills/#{name}/SKILL.md", """
        ---
        name: #{name}
        description: Package tools.
        ---
        """)

      files =
        Map.update!(files, "plugin.json", fn manifest ->
          manifest |> Formata.JSON.decode!() |> Map.put("name", name) |> Formata.JSON.encode!()
        end)

      {:ok, _} = Plugins.import_files(files, %{identity: "local/ui-plugin"})
    end

    [plugin] = Plugins.list_plugins()
    [updated, original] = Plugins.list_releases(plugin.id)
    path = "/plugins/#{plugin.id}"
    {:ok, candidate_view, _} = live(conn, path)
    assert has_element?(candidate_view, "#plugin-contents", "updated-tools")
    refute has_element?(candidate_view, "#plugin-contents", "original-tools")

    {:ok, _} = Plugins.publish_release(original.id)
    {:ok, stable_view, _} = live(conn, path)
    assert has_element?(stable_view, "h1", "original-tools")
    assert has_element?(stable_view, "#plugin-contents", "original-tools")
    refute has_element?(stable_view, "#plugin-contents", "updated-tools")

    {:ok, _} =
      Plugins.Marketplaces.update(Plugins.Marketplaces.backplane!(), %{release_ids: [updated.id]})

    {:ok, marketplace, _} = live(conn, "/plugins/marketplace")
    refute has_element?(marketplace, "#published-plugins-pagination")
    pinned_path = "#{path}?release_id=#{updated.id}"

    {:ok, details, _} =
      marketplace
      |> element("#published-plugins-table a[href='#{pinned_path}']")
      |> render_click()
      |> follow_redirect(conn, pinned_path)

    assert has_element?(details, "h1", "updated-tools")
    assert has_element?(details, "#plugin-contents", "updated-tools")
    refute has_element?(details, "#plugin-contents", "original-tools")
  end

  test "a missing, malformed or foreign version cannot open plugin details", %{conn: conn} do
    selected = release()
    {:ok, foreign} = Plugins.import_files(package(), %{publisher: "other"})

    for id <- ["", "invalid", Ecto.UUID.generate(), foreign.id] do
      assert_error_sent(404, fn ->
        get(conn, "/plugins/#{selected.plugin_id}?release_id=#{id}")
      end)
    end
  end

  test "plugin details handle packages without components and plugins without a release", %{
    conn: conn
  } do
    {:ok, release} = Plugins.import_files(Map.take(package(), ["plugin.json"]))
    {:ok, packaged, _} = live(conn, "/plugins/#{release.plugin_id}")
    assert has_element?(packaged, "#plugin-contents", ~r/no .*component/i)
    assert has_element?(packaged, "#plugin-metadata", "local")

    versionless =
      Backplane.Repo.insert!(%Backplane.Plugins.Plugin{
        identity: "local/empty-plugin",
        publisher: "local",
        name: "empty-plugin"
      })

    {:ok, view, _} = live(conn, "/plugins/#{versionless.id}")
    assert has_element?(view, "h1", "empty-plugin")
    assert has_element?(view, "#plugin-contents", ~r/no .*?(release|version|package)/i)
    assert has_element?(view, "#plugin-metadata", "local")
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
             "#marketplace-release-#{candidate.plugin_id} option[value='latest'][selected]",
             "Latest (automatic)"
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

  test "refreshing marketplace options retains the search and unpublished selection", %{
    conn: conn
  } do
    first = release()
    {:ok, view, _} = live(conn, "/plugins/marketplace/new")
    render_hook(view, "marketplace-search", %{"q" => "ui-plugin"})

    render_change(view, "change-marketplace", %{
      "marketplace" => %{"enabled_plugins" => [first.plugin_id], "versions" => %{}}
    })

    for name <- ["ui-plugin-new", "unrelated"] do
      files = Map.update!(package(), "plugin.json", &String.replace(&1, "ui-plugin", name))
      {:ok, _} = Plugins.import_files(files)
    end

    view |> element("#marketplace-pagination-refresh") |> render_click()
    assert has_element?(view, "#marketplace-pagination-range", "1–2/2")
    assert has_element?(view, "#marketplace-pagination-selected", "1 selected")
    assert has_element?(view, "#marketplace-enable-#{first.plugin_id}[checked]")

    assert has_element?(
             view,
             "#marketplace-release-#{first.plugin_id} option[value='latest'][selected]",
             String.slice(first.artifact_digest, 0, 12)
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

    assert has_element?(view, "#plugin-marketplace-form [role=status]", "20 selected. 0 outside")
    view |> marketplace_form(%{"versions" => %{first.plugin_id => first.id}}) |> render_change()
    view |> element("#marketplace-pagination button.pagination-next") |> render_click()
    refute has_element?(view, "#marketplace-enable-#{first.plugin_id}")
    refute has_element?(view, "#marketplace-enable-#{last.plugin_id}[checked]")
    assert has_element?(view, "#marketplace-select-all[aria-checked=false]")
    assert has_element?(view, "#plugin-marketplace-form [role=status]", "20 selected. 20 outside")
    # LiveView includes an unused-input marker for the untouched version selector.
    render_change(view, "change-marketplace", %{
      "_target" => ["marketplace", "enabled_plugins"],
      "marketplace" => %{
        "enabled_plugins" => ["", last.plugin_id],
        "versions" => %{last.plugin_id => last.id, "_unused_#{last.plugin_id}" => ""}
      }
    })

    assert has_element?(view, "#plugin-marketplace-form [role=status]", "21 selected")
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
    assert has_element?(view, "#plugin-marketplace-form [role=status]", "21 selected")

    assert {:ok, published, _} =
             view
             |> marketplace_form(%{})
             |> render_submit()
             |> follow_redirect(conn, "/plugins/marketplace")

    assert has_element?(published, "#published-plugins-pagination-range", "1–20/21")
    refute has_element?(published, "#published-plugins-table tr", "tool-27")
    published |> element("#published-plugins-pagination button.pagination-next") |> render_click()
    assert has_element?(published, "#published-plugins-table tr", "tool-27")
    assert has_element?(published, "#published-plugins-pagination-range", "21–21/21")

    [market] = Backplane.Plugins.Marketplaces.list()
    expected = Enum.take(releases, 20) ++ [last]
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
    assert has_element?(view, "#marketplace-pagination-range", "1–20/27")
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

  test "marketplace selection pins releases and client setup shares a single Git URL", %{
    conn: conn
  } do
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
    assert has_element?(view, "#published-plugins", "No plugins published")
    refute has_element?(view, "#published-plugins-table")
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
             "#marketplace-release-#{first.plugin_id} option[value='latest'][selected]",
             "Candidate"
           )

    assert has_element?(
             view,
             "#marketplace-release-#{imported.plugin_id} option[value='latest'][selected]",
             String.slice(imported.artifact_digest, 0, 12)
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

    assert has_element?(view, "#published-plugins-table tbody tr", "Unversioned")
    refute has_element?(view, "dialog#marketplace-access")
    refute render(view) =~ "/marketplaces/backplane"
    view |> element("#connect-marketplace") |> render_click()

    dialog = "dialog#marketplace-access"
    assert has_element?(view, dialog, Backplane.WebOrigins.api_url("/marketplaces/backplane"))
    refute render(view) =~ "/marketplaces/backplane.git"
    assert has_element?(view, dialog <> " button[aria-label='Copy marketplace Git URL']")
    assert has_element?(view, dialog <> " button[command=close][commandfor=marketplace-access]")

    for text <- [
          ".agents/plugins/marketplace.json",
          ".claude-plugin/marketplace.json",
          ".cursor-plugin/marketplace.json",
          ".grok-plugin/marketplace.json",
          ".agy-plugin/marketplace.json",
          ".sigma-plugin/marketplace.json",
          ".synapsis-plugin/marketplace.json",
          ".antigravity-plugin/plugin.json",
          "git clone --depth 1 <git-url> ~/.cache/backplane-marketplace",
          "agy plugin install ~/.cache/backplane-marketplace/<plugin-source-dir>",
          "reset to origin/main",
          "grok plugin marketplace add",
          "codex plugin marketplace add",
          "Claude Code",
          "/plugin marketplace add",
          "Cursor",
          "~/.cursor/plugins/local/"
        ] do
      assert has_element?(view, dialog, text)
    end

    refute has_element?(view, dialog, "/marketplaces/backplane/sigma")
    refute has_element?(view, dialog, "/marketplaces/backplane/synapsis")

    refute render(view) =~ "/codex.git"
    refute render(view) =~ "/cursor.git"
    render_hook(view, "cancel", %{})
    refute has_element?(view, dialog)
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
    assert has_element?(view, "#published-plugins-table tr", "Renamed upstream")

    render_hook(view, "table-filter", %{"source" => ["Original"]})
    refute has_element?(view, "#published-plugins-table tbody tr")
    assert has_element?(view, "#published-plugins-table-grid")
    render_hook(view, "table-filter", %{"source" => ["Original", "Renamed upstream"]})
    assert has_element?(view, "#published-plugins-table tbody", "Renamed upstream")
    render_hook(view, "table-filter", %{})
    assert has_element?(view, "#published-plugins-table tbody", "Renamed upstream")

    refute has_element?(
             view,
             "#published-plugins-table a[href='/plugins/#{local.plugin_id}?release_id=#{local.id}']"
           )

    {:ok, editor, _} = live(conn, "/plugins/marketplace/backplane/edit")
    render_hook(editor, "marketplace-search", %{"q" => "renamed upstream"})
    assert has_element?(editor, "#marketplace-pagination-range", "1–1/1")
    assert has_element?(editor, "#marketplace-enable-#{remote.plugin_id}[checked]")

    render_hook(editor, "marketplace-search", %{
      "q" => "",
      "source" => ["Renamed upstream", Plugins.get_plugin(local.plugin_id).publisher]
    })

    assert has_element?(editor, "#marketplace-enable-#{remote.plugin_id}")
    assert has_element?(editor, "#marketplace-enable-#{local.plugin_id}")
    render_hook(editor, "marketplace-search", %{"q" => "", "source" => ["Renamed upstream"]})
    refute has_element?(editor, "#marketplace-enable-#{local.plugin_id}")

    {:ok, _} = Plugins.set_enabled(remote.plugin_id, false)
    {:ok, view, _} = live(conn, "/plugins/marketplace")
    refute has_element?(view, "#published-plugins-table tr", "Renamed upstream")

    assert has_element?(
             view,
             "#published-plugins-table a[href='/plugins/#{local.plugin_id}?release_id=#{local.id}']"
           )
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
