defmodule Backplane.Admin.LayoutsTest do
  use ExUnit.Case, async: true

  alias Backplane.Admin.Layouts

  test "all sidebar icons use original Duskmoon catalog IDs" do
    icons = MapSet.new(DuskmoonPhoenix.Component.Icon.Original.icon_names())

    for %{path: path} <- Layouts.top_nav_items(),
        group <- Layouts.left_nav_items(path),
        item <- [group | Map.get(group, :items, [])] do
      assert "ui:" <> _ = item.icon
      assert item.icon in icons
    end
  end

  test "desktop grouping keeps standalone links before the separate System groups" do
    assert [links, monitor, diagnostics, logs] = Layouts.left_nav_groups("/system/monitor/plans")

    assert [links.id, monitor.id, diagnostics.id, logs.id] == [
             "links-system-config",
             "monitor",
             "diagnostics",
             "log"
           ]

    assert Enum.map(links.items, & &1.to) == [
             "/system/config",
             "/system/clients",
             "/system/endpoints",
             "/system/credentials",
             "/system/host-agents"
           ]

    assert Enum.map(monitor.items, & &1.to) == [
             "/system/monitor/plans",
             "/system/monitor/api-usage"
           ]

    assert Enum.map(diagnostics.items, & &1.to) == [
             "/system/diagnostics",
             "/system/diagnostics/health",
             "/system/diagnostics/settings",
             "/system/diagnostics/resolutions"
           ]

    assert hd(logs.items).to == "/system/logs/llm"
  end

  test "standalone Dashboard links remain after the Overview group" do
    assert [overview, links] = Layouts.left_nav_groups("/dashboard/overview")
    assert overview.id == "overview"
    assert links.id == "links-dashboard-usage-plans"
    assert Enum.map(links.items, & &1.to) == ["/dashboard/usage/plans", "/dashboard/usage/api"]
  end

  test "Plugins opens Marketplace first and offers Catalog, Craft and Upstreams" do
    assert %{path: "/plugins/marketplace"} =
             Enum.find(Layouts.top_nav_items(), &(&1.section == :plugins))

    assert Enum.map(Layouts.left_nav_items("/plugins/marketplace"), &{&1.label, &1.path}) == [
             {"Marketplace", "/plugins/marketplace"},
             {"Catalog", "/plugins"},
             {"Craft", "/plugins/craft"},
             {"Upstreams", "/plugins/upstreams"},
             {"Installations", "/plugins/installations"}
           ]
  end

  test "legacy plugin sources redirects to Upstreams" do
    conn = Plug.Test.conn(:get, "/plugins/sources") |> Backplane.Admin.Endpoint.call([])
    assert Phoenix.ConnTest.redirected_to(conn) == "/plugins/upstreams"
  end

  test "legacy plugin releases redirects to Catalog" do
    conn = Plug.Test.conn(:get, "/plugins/releases") |> Backplane.Admin.Endpoint.call([])
    assert Phoenix.ConnTest.redirected_to(conn) == "/plugins"
  end

  test "the removed Distribution URL returns not found" do
    Phoenix.ConnTest.assert_error_sent(404, fn ->
      Plug.Test.conn(:get, "/plugins/distribution") |> Backplane.Admin.Endpoint.call([])
    end)
  end

  test "active navigation follows nested routes across all sections" do
    for {path, expected_id} <- [
          {"/dashboard/overview", "dashboard-overview"},
          {"/dashboard/usage/llm", "dashboard-usage-llm"},
          {"/llama/providers/example", "llama-providers"},
          {"/llama/llm/example/edit", "llama-llm"},
          {"/llama/llm/example/models", "llama-llm"},
          {"/mcp/upstreams/new", "mcp-upstreams"},
          {"/memory/sessions/example", "memory-sessions"},
          {"/skills/browse/example", "skills-browse"},
          {"/plugins/marketplace", "plugins-marketplace"},
          {"/plugins/upstreams", "plugins-upstreams"},
          {"/plugins/craft", "plugins-craft"},
          {"/auth/oauth/clients/example/edit", "auth-oauth-clients"},
          {"/system/credentials/new", "system-credentials"}
        ] do
      assert Layouts.active_left_nav_id(path) == expected_id
    end
  end

  test "Diagnostics siblings and issue details each have one navigation owner" do
    for {path, expected_id} <- [
          {"/system/diagnostics", "system-diagnostics"},
          {"/system/diagnostics/issues/123", "system-diagnostics"},
          {"/system/diagnostics/runs/source/run", "system-diagnostics"},
          {"/system/diagnostics/health", "system-diagnostics-health"},
          {"/system/diagnostics/settings", "system-diagnostics-settings"},
          {"/system/diagnostics/resolutions", "system-diagnostics-resolutions"}
        ] do
      assert Layouts.active_left_nav_id(path) == expected_id

      matches =
        path
        |> Layouts.left_nav_items()
        |> Enum.flat_map(fn group -> Map.get(group, :items, [group]) end)
        |> Enum.filter(&Layouts.active_left_nav?(path, &1))

      assert length(matches) == 1
    end
  end

  test "Overview entries require an exact route match" do
    assert Layouts.active_left_nav_id("/memory") == "memory"
    assert Layouts.active_left_nav_id("/skills") == "skills"

    refute Layouts.active_left_nav_id("/memory/not-a-menu-item") == "memory"
    refute Layouts.active_left_nav_id("/skills/not-a-menu-item") == "skills"

    refute Layouts.active_left_nav_id("/dashboard/overview/not-a-menu-item") ==
             "dashboard-overview"
  end

  test "API capabilities belong to Llama without a separate top-level menu" do
    refute Enum.any?(Layouts.top_nav_items(), &(&1.label == "API Proxy"))
    llama = Layouts.left_nav_items("/llama/providers")

    for path <- [
          "/llama/llm",
          "/llama/openai/decisions",
          "/llama/openai/images",
          "/llama/embedding",
          "/llama/openai/speech",
          "/llama/openai/transcription",
          "/llama/openai/realtime",
          "/llama/openai/live"
        ] do
      assert Enum.any?(llama, &(&1.path == path))
      assert Layouts.active_top_nav?(path, :llama)

      assert Layouts.active_left_nav_id(path) ==
               path |> String.trim_leading("/") |> String.replace("/", "-")
    end

    refute Enum.any?(llama, &(&1.path == "/llama/audio"))
  end
end
