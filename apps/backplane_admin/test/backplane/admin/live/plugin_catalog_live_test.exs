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

    assert has_element?(
             view,
             "header #catalog-selection-actions #catalog-enable[disabled][aria-label='Enable selected plugins'] svg"
           )

    assert has_element?(
             view,
             "header #catalog-selection-actions #catalog-disable[disabled][aria-label='Disable selected plugins'] svg"
           )

    render_click(view, "catalog-enable", %{"enabled" => "false"})
    refute render(view) =~ "0 plugins updated"
    assert dom_count(view, "#plugin-catalog tbody tr") == 20
    assert has_element?(view, header <> "[aria-checked=false]")

    view |> element("#catalog-select-#{first}") |> render_click()
    assert has_element?(view, "#catalog-enable:not([disabled])")
    assert has_element?(view, "#catalog-disable:not([disabled])")
    assert has_element?(view, header <> "[aria-checked=mixed]")
    view |> element(next) |> render_click()
    assert dom_count(view, "#plugin-catalog tbody tr") == 7
    assert has_element?(view, header <> "[aria-checked=false]")
    view |> element("#catalog-select-#{last}") |> render_click()
    assert has_element?(view, header <> "[aria-checked=mixed]")

    view |> element(previous) |> render_click()
    assert has_element?(view, "#catalog-select-#{first}[checked]")
    view |> element(header) |> render_click()
    assert has_element?(view, header <> "[aria-checked=true][checked]")
    assert dom_count(view, "#plugin-catalog tbody input[checked]") == 20
    assert has_element?(view, "#catalog-pagination-selected", "21 selected")

    view |> element(header) |> render_click()
    assert has_element?(view, header <> "[aria-checked=false]")
    assert has_element?(view, "#catalog-pagination-selected", "1 selected")
    view |> element("#catalog-select-#{first}") |> render_click()
    view |> element(next) |> render_click()
    assert has_element?(view, "#catalog-select-#{last}[checked]")
    assert dom_count(view, "#plugin-catalog tbody input[checked]") == 1
    view |> element("#catalog-disable") |> render_click()
    assert has_element?(view, "#availability-impact")
    view |> element("#confirm-impact") |> render_click()
    assert has_element?(view, "#catalog-enable[disabled]")
    assert has_element?(view, "#catalog-disable[disabled]")

    assert MapSet.new(Enum.reject(Plugins.list_plugins(), & &1.enabled), & &1.id) ==
             MapSet.new([first, last])

    {:ok, view, _} = live(conn, "/plugins")
    assert has_element?(view, "#plugin-catalog tr", ~r/plugin-101.*Disabled/s)
    assert has_element?(view, "#plugin-catalog tr", ~r/plugin-102.*Enabled/s)
    view |> element(header) |> render_click()
    assert has_element?(view, "#catalog-pagination-selected", "20 selected")
    view |> element("#catalog-enable") |> render_click()
    assert has_element?(view, "#availability-impact")
    view |> element("#confirm-impact") |> render_click()
    assert has_element?(view, "#catalog-enable[disabled]")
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
    stale_page = ids |> Enum.take(20) |> Enum.join(",")

    view |> element("#catalog-pagination button.pagination-next") |> render_click()
    view |> element("#catalog-select-#{last}") |> render_click()
    render_hook(view, "catalog-filter", %{"q" => "plugin-101"})
    assert has_element?(view, "#catalog-pagination-range", "1–1/1")
    assert has_element?(view, "#catalog-pagination-selected", "1 selected")
    assert has_element?(view, "#catalog-pagination-selected span", "1 outside this page")

    render_click(view, "catalog-selection", %{"id" => "page", "visible" => stale_page})
    refute has_element?(view, "#catalog-select-#{first}[checked]")

    view |> element(header) |> render_click()
    assert has_element?(view, "#catalog-pagination-selected", "2 selected")
    assert has_element?(view, "#catalog-pagination-selected span", "1 outside this page")
    view |> element(header) |> render_click()
    assert has_element?(view, "#catalog-pagination-selected", "1 selected")
    assert has_element?(view, "#catalog-pagination-selected span", "1 outside this page")
    view |> element(header) |> render_click()
    view |> element("#catalog-disable") |> render_click()
    assert has_element?(view, "#availability-impact")
    view |> element("#confirm-impact") |> render_click()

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

    assert dom_count(view, table) == 20
    assert has_element?(view, pager <> "-range", "1–20/27")
    assert has_element?(view, pager <> " select option[value='20'][selected]")
    view |> element("#catalog-select-#{first}") |> render_click()
    view |> form(pager <> "-size", %{"page_size" => "10"}) |> render_change()

    assert dom_count(view, table) == 10
    assert has_element?(view, pager <> "-range", "1–10/27")
    assert has_element?(view, pager <> " input[name=current][max='3']")
    assert has_element?(view, "#catalog-select-#{first}[checked]")
    view |> form(pager <> "-jumper", %{"current" => "3"}) |> render_submit()

    assert has_element?(view, pager <> " [aria-current=page]", "3")
    assert has_element?(view, pager <> "-range", "21–27/27")
    assert has_element?(view, pager <> "-selected", "1 selected")
    assert dom_count(view, table) == 7
    assert has_element?(view, table, "plugin-127")
    refute has_element?(view, table, "plugin-101")
    view |> element("#catalog-select-#{last}") |> render_click()
    view |> form(pager <> "-size", %{"page_size" => "20"}) |> render_change()

    assert has_element?(view, pager <> " [aria-current=page]", "1")
    assert has_element?(view, pager <> "-range", "1–20/27")
    assert dom_count(view, table) == 20
    assert has_element?(view, "#catalog-select-#{first}[checked]")
    assert has_element?(view, pager <> "-selected", "2 selected")
  end

  test "Craft and Upstreams page through the local plugins and the configured sources", %{
    conn: conn
  } do
    for n <- 101..126 do
      {:ok, _} = Plugins.import_files(%{"plugin.json" => manifest("plugin-#{n}")})

      {:ok, _} =
        Plugins.create_source(%{
          name: "Source #{n}",
          url: "https://github.com/example/plugins",
          enabled: n != 126,
          status: if(n == 126, do: "failed", else: "pending")
        })
    end

    for {route, table, pager, final_item, second_page} <- [
          {"/plugins/craft", "#craft-plugins", "#craft-pagination", "plugin-126", 6},
          {"/plugins/upstreams", "#plugin-sources", "#sources-pagination", "Source 126", 8}
        ] do
      {:ok, view, _} = live(conn, route)
      assert dom_count(view, table <> " tbody tr") == 20
      refute has_element?(view, table, final_item)
      view |> element(pager <> " button.pagination-next") |> render_click()
      assert dom_count(view, table <> " tbody tr") == second_page
      assert has_element?(view, table, final_item)
    end

    {:ok, view, _} = live(conn, "/plugins/upstreams")
    render_hook(view, "table-filter", %{"status" => ["false"]})
    assert has_element?(view, "#sources-pagination-range", "1–1/1")
    assert has_element?(view, "#plugin-sources", "Source 126")
    render_hook(view, "table-filter", %{"status" => ["true", "false"]})
    assert has_element?(view, "#sources-pagination-range", "1–20/28")
    render_hook(view, "table-filter", %{"sync" => ["not_synced", "failed"]})
    assert has_element?(view, "#sources-pagination-range", "1–3/3")
    assert has_element?(view, "#plugin-sources tbody", "Source 126")
    render_hook(view, "table-filter", %{"sync" => ["not_synced", "failed"], "status" => ["true"]})
    assert has_element?(view, "#sources-pagination-range", "1–2/2")
    assert has_element?(view, "#plugin-sources tbody", "Not synchronized yet")
    refute has_element?(view, "#plugin-sources tbody", "Source 126")
  end

  defp dom_count(view, selector) do
    view |> render() |> Floki.parse_document!() |> Floki.find(selector) |> length()
  end

  defmodule FixtureGit do
    alias Backplane.Plugins.Git

    def snapshot_with_metadata(url, ref, opts),
      do: Git.snapshot_with_metadata(local!(url), ref, Keyword.put(opts, :allow_local, true))

    def snapshots_with_metadata(url, ref, paths, opts),
      do:
        Git.snapshots_with_metadata(
          local!(url),
          ref,
          paths,
          Keyword.put(opts, :allow_local, true)
        )

    defp local!(url),
      do: :backplane_plugins |> Application.fetch_env!(__MODULE__) |> Map.fetch!(url)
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

      # Real Git fetches, restricted to the two known fixture URLs. The Git
      # runner deliberately ignores ambient URL rewrites and credential helpers.
      previous = Application.fetch_env(:backplane_plugins, :sync_adapter)

      Application.put_env(:backplane_plugins, FixtureGit, %{
        preset.url => repo,
        custom_url => repo
      })

      Application.put_env(:backplane_plugins, :sync_adapter, FixtureGit)

      on_exit(fn ->
        Application.delete_env(:backplane_plugins, FixtureGit)

        case previous do
          :error -> Application.delete_env(:backplane_plugins, :sync_adapter)
          {:ok, adapter} -> Application.put_env(:backplane_plugins, :sync_adapter, adapter)
        end
      end)

      {:ok, repo: repo, preset: preset, custom_url: custom_url}
    end

    test "syncing a built-in upstream imports the entire marketplace directly", %{
      conn: conn,
      preset: preset
    } do
      {:ok, view, _} = live(conn, "/plugins/upstreams")
      assert Plugins.list_sources() == []

      refute has_element?(view, "#builtin-marketplaces-heading")
      refute has_element?(view, "#configured-marketplaces-heading")

      for entry <- Presets.list() do
        assert has_element?(view, "#plugin-sources", entry.name)
        assert has_element?(view, "#sync-preset-#{entry.id}")
        refute has_element?(view, "#plugin-source-#{entry.id} [phx-click=delete-source]")
      end

      view |> element("#sync-preset-#{preset.id}") |> render_click()
      render_async(view, 5_000)
      refute has_element?(view, "#plugin-modal")
      [source] = Plugins.list_sources()
      assert source.url == preset.url
      assert source.status == "synced"
      refute has_element?(view, "#delete-source-#{source.id}")
      assert has_element?(view, "#toggle-source-#{source.id}")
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
