defmodule Backplane.Admin.AppearanceLiveTest do
  use Backplane.Admin.LiveCase

  test "renders appearance page with theme switcher", %{conn: conn} do
    {:ok, view, html} = live(conn, "/system/config/appearance")

    assert html =~ "Appearance"
    assert html =~ "Choose system theme preference: automatic, light, or dark."
    assert html =~ ~s(phx-hook="ThemeSegmentControl")
    assert has_element?(view, "h2", "Appearance")

    assert has_element?(
             view,
             "#appearance-display .settings-row #appearance-theme-switcher[role=group][aria-label='Theme preference']"
           )

    assert has_element?(
             view,
             ~s(#appearance-theme-switcher button[data-theme-value="default"][aria-pressed=true]),
             "Auto"
           )

    assert has_element?(
             view,
             ~s(#appearance-theme-switcher button[data-theme-value="sunshine"]),
             "Light"
           )

    assert has_element?(
             view,
             ~s(#appearance-theme-switcher button[data-theme-value="moonlight"]),
             "Dark"
           )

    for {theme, icon} <- [{"default", "theme-auto"}, {"sunshine", "sun"}, {"moonlight", "moon"}] do
      assert has_element?(
               view,
               ~s(#appearance-theme-switcher button[data-theme-value="#{theme}"] svg[data-icon="ui:#{icon}"])
             )
    end

    assert has_element?(view, ~s(#system-config-nav a[aria-current="page"]), "Appearance")
    assert has_element?(view, ~s(#admin-sidebar-navigation[data-active-nav="system-config"]))

    # Appbar does not contain the old theme switcher
    refute has_element?(view, "#admin-theme-switcher")
  end

  test "accepts theme changes without disconnecting", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/system/config/appearance")

    assert render_hook(view, "theme_changed", %{"theme" => "sunshine"}) =~ "Appearance"
    assert Process.alive?(view.pid)

    assert render_hook(view, "theme_changed", %{"theme" => "moonlight"}) =~ "Appearance"
    assert Process.alive?(view.pid)

    assert render_hook(view, "theme_changed", %{"theme" => "default"}) =~ "Appearance"
    assert Process.alive?(view.pid)
  end
end
