defmodule Backplane.Admin.MarketplacePreviewTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Admin.Audit
  alias Backplane.Plugins
  alias Backplane.Plugins.Marketplaces

  defp candidate(name, bytes) do
    {:ok, release} =
      Plugins.import_files(%{
        "plugin.json" =>
          Formata.JSON.encode!(%{
            "$schema" => Backplane.PluginProtocol.Manifest.schema(),
            "name" => name
          }),
        "assets/content" => bytes
      })

    release
  end

  defp edit(conn) do
    {:ok, view, _} = live(conn, "/plugins/marketplace/backplane/edit")
    view
  end

  defp select(view, releases) do
    render_change(view, "change-marketplace", %{
      "marketplace" => %{
        "enabled_plugins" => ["" | Enum.map(releases, & &1.plugin_id)],
        "versions" => Map.new(releases, &{&1.plugin_id, &1.id})
      }
    })
  end

  defp submit(view) do
    view |> form("#plugin-marketplace-form", %{}) |> render_submit()
  end

  test "checking a plugin follows new imports until a specific release is selected", %{conn: conn} do
    first = candidate("first", "one")
    view = edit(conn)
    selector = "#marketplace-release-#{first.plugin_id} option[value='latest'][selected]"
    checked = %{"marketplace" => %{"enabled_plugins" => [first.plugin_id]}}
    render_change(view, "change-marketplace", checked)
    assert has_element?(view, selector, "Latest (automatic)")
    second = candidate("first", "two")
    submit(view)
    assert has_element?(view, "#marketplace-conflict")
    view |> element("#marketplace-refresh-preview") |> render_click()
    assert has_element?(view, selector, String.slice(second.artifact_digest, 0, 12))
    assert has_element?(view, "#marketplace-impact-pins", "Latest (automatic)")
    assert {:ok, _, _} = view |> submit() |> follow_redirect(conn, "/plugins/marketplace")

    third = candidate("first", "three")
    assert Marketplaces.backplane!().release_ids == [third.id]
    view = edit(conn)
    assert has_element?(view, selector, String.slice(third.artifact_digest, 0, 12))
    select(view, [third])
    assert has_element?(view, "#marketplace-impact", "Update policy change")
    assert {:ok, _, _} = view |> submit() |> follow_redirect(conn, "/plugins/marketplace")

    fourth = candidate("first", "four")
    assert Marketplaces.backplane!().release_ids == [third.id]
    view = edit(conn)

    render_change(
      view,
      "change-marketplace",
      put_in(checked, ["marketplace", "versions"], %{first.plugin_id => "latest"})
    )

    assert {:ok, _, _} = view |> submit() |> follow_redirect(conn, "/plugins/marketplace")
    assert Marketplaces.backplane!().release_ids == [fourth.id]
  end

  test "two editors merge disjoint changes and see marketplace-only candidates", %{conn: conn} do
    a = candidate("first", "one")
    b = candidate("other", "two")
    left = edit(conn)
    right = edit(conn)
    select(left, [a])
    select(right, [b])
    assert has_element?(left, "#marketplace-impact", "Added")
    assert has_element?(left, "#marketplace-impact-pins", "Unpublished globally")
    assert {:ok, _, _} = left |> submit() |> follow_redirect(conn, "/plugins/marketplace")
    assert {:ok, _, _} = right |> submit() |> follow_redirect(conn, "/plugins/marketplace")
    assert Enum.sort(Marketplaces.backplane!().release_ids) == Enum.sort([a.id, b.id])
    assert Audit.count(%{action: "marketplace.publish"}) == 2
    assert Plugins.catalog().data == []
  end

  test "a conflict keeps the selected exact release and refresh rebases only edits", %{conn: conn} do
    old = candidate("first", "one")
    newer = candidate("first", "two")
    other = candidate("other", "three")
    left = edit(conn)
    right = edit(conn)
    select(left, [old, other])
    select(right, [newer])
    assert {:ok, _, _} = left |> submit() |> follow_redirect(conn, "/plugins/marketplace")
    submit(right)
    assert has_element?(right, "#marketplace-conflict", String.slice(old.artifact_digest, 0, 12))

    assert has_element?(
             right,
             "#marketplace-release-#{old.plugin_id} option[value='#{newer.id}'][selected]"
           )

    assert has_element?(right, "#plugin-marketplace-form button[type=submit][disabled]")
    assert Audit.count(%{action: "marketplace.publish"}) == 1
    right |> element("#marketplace-refresh-preview") |> render_click()
    refute has_element?(right, "#marketplace-conflict")
    assert has_element?(right, "#marketplace-impact", "Version change")
    assert has_element?(right, "#marketplace-enable-#{other.plugin_id}[checked]")
    assert {:ok, _, _} = right |> submit() |> follow_redirect(conn, "/plugins/marketplace")
    assert Enum.sort(Marketplaces.backplane!().release_ids) == Enum.sort([newer.id, other.id])
  end

  test "disabled pins stay read-only when a market is cleared", %{conn: conn} do
    a = candidate("first", "one")
    b = candidate("other", "two")
    {:ok, _} = Marketplaces.update(Marketplaces.backplane!(), %{release_ids: [a.id, b.id]})
    {:ok, _} = Plugins.set_enabled(b.plugin_id, false)
    view = edit(conn)
    refute has_element?(view, "#marketplace-enable-#{b.plugin_id}")
    assert has_element?(view, "#marketplace-impact-retained", "other")
    select(view, [])
    assert has_element?(view, "#marketplace-impact", "leave this marketplace empty")
    assert {:ok, _, _} = view |> submit() |> follow_redirect(conn, "/plugins/marketplace")
    assert {:ok, []} = Marketplaces.catalog("backplane")
    assert Marketplaces.backplane!().release_ids == [b.id]
  end
end
