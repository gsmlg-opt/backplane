defmodule Backplane.Admin.PluginCatalogLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Plugins
  alias Backplane.Plugins.Presets
  alias Backplane.PluginProtocol.Manifest

  test "Catalog header selects and clears only this page while bulk actions use all checked rows",
       %{conn: conn} do
    plugins =
      for n <- 101..127 do
        {:ok, release} = Plugins.import_files(%{"plugin.json" => manifest("plugin-#{n}")})
        release.plugin_id
      end

    first = hd(plugins)
    last = List.last(plugins)
    header = "#catalog-select-all"
    next = "#catalog-pagination button.pagination-next"
    previous = "#catalog-pagination button.pagination-prev"
    {:ok, view, _} = live(conn, "/plugins")
    refute has_element?(view, "#catalog-enable")
    refute has_element?(view, "#catalog-disable")
    assert dom_count(view, "#plugin-catalog tbody tr") == 25
    assert has_element?(view, header <> "[aria-checked=false]")

    view |> element("#catalog-select-#{first}") |> render_click()
    assert has_element?(view, header <> "[aria-checked=mixed]")
    view |> element(next) |> render_click()
    assert dom_count(view, "#plugin-catalog tbody tr") == 2
    assert has_element?(view, header <> "[aria-checked=false]")
    view |> element("#catalog-select-#{last}") |> render_click()
    assert has_element?(view, header <> "[aria-checked=mixed]")

    view |> element(previous) |> render_click()
    assert has_element?(view, "#catalog-select-#{first}[checked]")
    view |> element(header) |> render_click()
    assert has_element?(view, header <> "[aria-checked=true][checked]")
    assert dom_count(view, "#plugin-catalog tbody input[checked]") == 25
    assert has_element?(view, "[role=status]", "26 selected")

    view |> element(header) |> render_click()
    assert has_element?(view, header <> "[aria-checked=false]")
    assert has_element?(view, "[role=status]", "1 selected")
    view |> element("#catalog-select-#{first}") |> render_click()
    view |> element(next) |> render_click()
    assert has_element?(view, "#catalog-select-#{last}[checked]")
    assert dom_count(view, "#plugin-catalog tbody input[checked]") == 1
    view |> element("#catalog-disable") |> render_click()
    refute has_element?(view, "#catalog-enable")
    refute has_element?(view, "#catalog-disable")

    assert MapSet.new(Enum.reject(Plugins.list_plugins(), & &1.enabled), & &1.id) ==
             MapSet.new([first, last])

    {:ok, view, _} = live(conn, "/plugins")
    assert has_element?(view, "#plugin-catalog tr", ~r/plugin-101.*Disabled/s)
    assert has_element?(view, "#plugin-catalog tr", ~r/plugin-102.*Enabled/s)
    view |> element(header) |> render_click()
    assert has_element?(view, "[role=status]", "25 selected")
    view |> element("#catalog-enable") |> render_click()
    refute has_element?(view, "#catalog-enable")
    assert Enum.map(Enum.reject(Plugins.list_plugins(), & &1.enabled), & &1.id) == [last]
  end

  test "Catalog select all follows the filtered page and preserves hidden selections", %{
    conn: conn
  } do
    ids =
      for n <- 101..127 do
        {:ok, release} = Plugins.import_files(%{"plugin.json" => manifest("plugin-#{n}")})
        release.plugin_id
      end

    [first | _] = ids
    last = List.last(ids)
    {:ok, view, _} = live(conn, "/plugins")
    header = "#catalog-select-all"
    stale_page = ids |> Enum.take(25) |> Enum.join(",")

    view |> element("#catalog-pagination button.pagination-next") |> render_click()
    view |> element("#catalog-select-#{last}") |> render_click()
    render_hook(view, "catalog-filter", %{"q" => "plugin-101"})
    assert has_element?(view, "#catalog-pagination-range", "1–1/1")
    assert has_element?(view, "[role=status]", "1 selected. 1 outside this page")

    render_click(view, "catalog-selection", %{"id" => "page", "visible" => stale_page})
    refute has_element?(view, "#catalog-select-#{first}[checked]")

    view |> element(header) |> render_click()
    assert has_element?(view, "[role=status]", "2 selected. 1 outside this page")
    view |> element(header) |> render_click()
    assert has_element?(view, "[role=status]", "1 selected. 1 outside this page")
    view |> element(header) |> render_click()
    view |> element("#catalog-disable") |> render_click()

    assert MapSet.new(Enum.reject(Plugins.list_plugins(), & &1.enabled), & &1.id) ==
             MapSet.new([first, last])
  end

  test "Catalog changes page size and jumps using the full row count", %{conn: conn} do
    plugins =
      for n <- 101..127 do
        {:ok, release} = Plugins.import_files(%{"plugin.json" => manifest("plugin-#{n}")})
        release.plugin_id
      end

    first = hd(plugins)
    last = List.last(plugins)
    table = "#plugin-catalog tbody tr"
    pager = "#catalog-pagination"
    {:ok, view, _} = live(conn, "/plugins")

    assert dom_count(view, table) == 25
    assert has_element?(view, pager <> "-range", "1–25/27")
    assert has_element?(view, pager <> " select option[value='25'][selected]")
    view |> element("#catalog-select-#{first}") |> render_click()
    view |> form(pager <> "-size", %{"page_size" => "10"}) |> render_change()

    assert dom_count(view, table) == 10
    assert has_element?(view, pager <> "-range", "1–10/27")
    assert has_element?(view, pager <> " input[name=current][max='3']")
    assert has_element?(view, "#catalog-select-#{first}[checked]")
    view |> form(pager <> "-jumper", %{"current" => "3"}) |> render_submit()

    assert has_element?(view, pager <> " [aria-current=page]", "3")
    assert has_element?(view, pager <> "-range", "21–27/27")
    assert dom_count(view, table) == 7
    assert has_element?(view, table, "plugin-127")
    refute has_element?(view, table, "plugin-101")
    view |> element("#catalog-select-#{last}") |> render_click()
    view |> form(pager <> "-size", %{"page_size" => "20"}) |> render_change()

    assert has_element?(view, pager <> " [aria-current=page]", "1")
    assert has_element?(view, pager <> "-range", "1–20/27")
    assert dom_count(view, table) == 20
    assert has_element?(view, "#catalog-select-#{first}[checked]")
    assert has_element?(view, "[role=status]", "2 selected")
  end

  test "Craft and Upstreams page through the local plugins and the configured sources", %{
    conn: conn
  } do
    for n <- 101..126 do
      {:ok, _} = Plugins.import_files(%{"plugin.json" => manifest("plugin-#{n}")})

      {:ok, _} =
        Plugins.create_source(%{name: "Source #{n}", url: "https://github.com/example/plugins"})
    end

    for {route, table, pager, final_item} <- [
          {"/plugins/craft", "#craft-plugins", "#craft-pagination", "plugin-126"},
          {"/plugins/upstreams", "#plugin-sources", "#sources-pagination", "Source 126"}
        ] do
      {:ok, view, _} = live(conn, route)
      assert dom_count(view, table <> " tbody tr") == 25
      refute has_element?(view, table, final_item)
      view |> element(pager <> " button.pagination-next") |> render_click()
      assert dom_count(view, table <> " tbody tr") == 1
      assert has_element?(view, table, final_item)
    end
  end

  test "plugin details paginate release history and each release's installation reports separately",
       %{conn: conn} do
    releases =
      for n <- 101..126 do
        {:ok, release} =
          Plugins.import_files(%{
            "plugin.json" => manifest("tool"),
            "version.txt" => to_string(n)
          })

        release
      end

    first = hd(releases)
    latest = List.last(releases)
    {:ok, _} = Plugins.publish_release(latest.id)

    for n <- 101..126 do
      {:ok, installation} = Plugins.set_desired("agent:#{n}", latest.plugin_id, latest.id)
      {:ok, _} = Plugins.report_installation(installation.id, %{actual_release_id: latest.id})
    end

    {:ok, view, _} = live(conn, "/plugins/#{latest.plugin_id}")
    assert dom_count(view, "[id^='plugin-release-']") == 25
    refute has_element?(view, "#plugin-release-#{first.id}")
    report_table = "#plugin-component-reports-#{latest.id}"
    assert dom_count(view, report_table <> " tbody tr") == 25
    view |> element("#reports-#{latest.id}-pagination button.pagination-next") |> render_click()
    assert dom_count(view, report_table <> " tbody tr") == 1
    assert has_element?(view, report_table, "agent:126")
    assert has_element?(view, "#releases-pagination [aria-current=page]", "1")
    view |> element("#releases-pagination button.pagination-next") |> render_click()
    assert dom_count(view, "[id^='plugin-release-']") == 1
    assert has_element?(view, "#plugin-release-#{first.id}")
    refute has_element?(view, "#plugin-release-#{latest.id}")
  end

  defp dom_count(view, selector) do
    view |> render() |> Floki.parse_document!() |> Floki.find(selector) |> length()
  end

  describe "whole-marketplace synchronization" do
    @describetag :tmp_dir
    setup %{tmp_dir: directory} do
      [preset | _] = Presets.list()
      custom_url = "https://github.com/example/catalog-test"
      repo = Path.join(directory, "upstream")
      File.mkdir_p!(repo)
      git!(repo, ["init", "--quiet", "--initial-branch=main"])
      git!(repo, ["config", "uploadpack.allowFilter", "true"])
      git!(repo, ["config", "uploadpack.allowAnySHA1InWant", "true"])

      entries =
        for name <- ["one", "two"] do
          path = Path.join("plugins", name)
          File.mkdir_p!(Path.join(repo, path))
          File.write!(Path.join([repo, path, "plugin.json"]), manifest(name))
          %{"name" => name, "source" => "./" <> path}
        end

      index = Path.join(repo, preset.path)
      File.mkdir_p!(Path.dirname(index))
      File.write!(index, Formata.JSON.encode!(%{"name" => "fixture", "plugins" => entries}))
      git!(repo, ["add", "--force", "."])

      git!(repo, [
        "-c",
        "user.name=Test",
        "-c",
        "user.email=test@example.test",
        "commit",
        "--quiet",
        "-m",
        "Plugin fixtures"
      ])

      # Exercise the same Git fetch used by LiveView while confining transport to the fixture.
      config = Path.join(directory, "gitconfig")

      for url <- [preset.url, custom_url] do
        git!(repo, ["config", "--file", config, "--add", "url.file://#{repo}.insteadOf", url])
      end

      env = %{"GIT_ALLOW_PROTOCOL" => "file", "GIT_CONFIG_GLOBAL" => config}
      previous = Map.new(env, fn {key, _value} -> {key, System.get_env(key)} end)

      on_exit(fn ->
        Enum.each(previous, fn
          {key, nil} -> System.delete_env(key)
          {key, value} -> System.put_env(key, value)
        end)
      end)

      System.put_env(env)
      {:ok, repo: repo, preset: preset, custom_url: custom_url}
    end

    test "syncing a built-in upstream imports the entire marketplace directly", %{
      conn: conn,
      preset: preset
    } do
      {:ok, view, _} = live(conn, "/plugins/upstreams")
      assert Plugins.list_sources() == []

      for entry <- Presets.list(),
          do: assert(has_element?(view, "#sync-preset-#{entry.id}", "Sync all plugins"))

      view |> element("#sync-preset-#{preset.id}") |> render_click()
      render_async(view, 5_000)
      refute has_element?(view, "#plugin-modal")
      [source] = Plugins.list_sources()
      assert source.url == preset.url
      assert source.status == "synced"
      assert Enum.map(Plugins.list_plugins(), & &1.name) == ["one", "two"]
    end

    test "saving a marketplace starts syncing it and a failed sync can be retried from its row",
         %{
           conn: conn,
           custom_url: url,
           repo: repo
         } do
      {:ok, view, _} = live(conn, "/plugins/upstreams")
      view |> element("#add-plugin-source") |> render_click()

      view
      |> form("#plugin-source-form", %{
        "source" => %{"name" => "Team", "url" => url, "ref" => "team", "kind" => "marketplace"}
      })
      |> render_submit()

      assert render_async(view, 5_000) =~ "Source sync failed"
      refute has_element?(view, "#plugin-modal")
      [source] = Plugins.list_sources()
      assert source.status == "failed"
      assert Plugins.list_plugins() == []

      git!(repo, ["branch", "team"])
      view |> element("#sync-source-#{source.id}") |> render_click()
      render_async(view, 5_000)
      refute has_element?(view, "#plugin-modal")
      assert Plugins.get_source(source.id).status == "synced"
      assert Enum.map(Plugins.list_plugins(), & &1.name) == ["one", "two"]
    end
  end

  defp manifest(name), do: Formata.JSON.encode!(%{"$schema" => Manifest.schema(), "name" => name})

  defp git!(directory, args) do
    assert {_, 0} =
             System.cmd(
               "git",
               [
                 "-C",
                 directory,
                 "-c",
                 "core.hooksPath=/dev/null",
                 "-c",
                 "commit.gpgsign=false" | args
               ],
               stderr_to_stdout: true
             )
  end
end
