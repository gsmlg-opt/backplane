defmodule Backplane.Admin.PluginInstallationsLiveTest do
  use Backplane.Admin.LiveCase, async: false
  alias Backplane.{Clients, Plugins}

  test "assign only global releases, show unconfirmed observations and explicitly retire", %{
    conn: conn
  } do
    manifest =
      Formata.JSON.encode!(%{
        "$schema" => "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
        "name" => "managed"
      })

    {:ok, first} = Plugins.import_files(%{"plugin.json" => manifest})
    {:ok, other} = Plugins.import_files(%{"plugin.json" => manifest, "assets/a" => "later"})
    {:ok, _} = Plugins.publish_release(first.id)

    {:ok, client, _} =
      Clients.issue_client(%{name: "worker", scopes: ["plugin::read", "plugin::install"]})

    target = "client:" <> client.id

    {:ok, view, html} = live(conn, "/plugins/installations?plugin_id=#{first.plugin_id}")
    assert html =~ "native Git clients"
    modal = view |> element("#add-assignment") |> render_click()
    assert modal =~ first.id
    refute modal =~ other.id
    assert modal =~ "Marketplace pins"

    html =
      view
      |> form("#assignment-form", assignment: %{target: target, release_id: first.id})
      |> render_submit()

    assert html =~ "No report"
    assert html =~ target
    [i] = Plugins.list_installations()

    {:ok, _} =
      Plugins.report_installation(i.id, %{status: "installed", actual_release_id: first.id})

    html = render_click(view, "page", %{"refresh" => "true"})
    assert html =~ "Pending confirmation"

    view |> element("#toggle-#{i.id}") |> render_click()
    refute Plugins.get_installation(i.id).enabled
    view |> element("#revoke-#{i.id}") |> render_click()
    render_click(view, "cancel", %{})
    assert Plugins.get_installation(i.id)
    view |> element("#revoke-#{i.id}") |> render_click()
    assert view |> element("#assignment-form") |> render_submit() =~ "Revocation pending"
    refute Plugins.get_installation(i.id)
  end
end
