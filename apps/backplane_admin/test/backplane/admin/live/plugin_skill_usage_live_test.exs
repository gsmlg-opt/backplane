defmodule Backplane.Admin.PluginSkillUsageLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.PluginProtocol.{Archive, Manifest}
  alias Backplane.Plugins
  alias Backplane.Plugins.{Builds, Craft}

  @manifest %{"$schema" => Manifest.schema(), "name" => "reviewer", "version" => "1"}

  @tag :tmp_dir
  test "an explicitly selected older build only upgrades to the reviewed revision after refresh",
       %{conn: conn, tmp_dir: dir} do
    r7 = review(dir, "seven")
    {:ok, a} = Craft.create(@manifest, [r7], [], %{})
    {:ok, _} = Craft.revise(a.plugin_id, a.id, %{@manifest | "version" => "3"}, [], [], %{})
    [build] = Builds.list(a.id)
    r8 = review(dir, "eight")

    path = "/plugins/craft/#{a.plugin_id}/versions/new"
    {:ok, latest, _} = live(conn, path)
    latest |> form("#craft-base-form", %{"base" => build.id}) |> render_change()
    {location, _} = assert_redirect(latest)

    assert URI.decode_query(URI.parse(location).query) == %{
             "release_id" => a.id,
             "build_id" => build.id
           }

    {:ok, view, _} = live(conn, location)
    assert has_element?(view, "#plugin-skill-revisions", r7["revision"])
    assert has_element?(view, "#plugin-skill-revisions", r8["revision"])

    view
    |> form("#plugin-compose-form", %{"compose" => %{"upgrades" => [r7["skill_id"]]}})
    |> render_change()

    view |> element("#craft-compare") |> render_click()
    assert has_element?(view, "#craft-comparison", "+ eight")
    assert length(Plugins.list_releases(a.plugin_id)) == 2
    review(dir, "nine")
    view |> element("#craft-skill-pagination-refresh") |> render_click()
    assert has_element?(view, "#plugin-skill-revisions", r8["revision"])
    view |> form("#plugin-compose-form") |> render_submit()
    assert_redirect(view, "/plugins/craft")
    [b | _] = Plugins.list_releases(a.plugin_id)
    assert b.upstream_version == "1"
    assert b.provenance["composition"]["skills"] == [r8]
    assert {:ok, %{"skills/review/assets/example" => "eight"}} = Archive.unpack(b.artifact)

    {:ok, detail, _} = live(conn, "/plugins/#{a.plugin_id}?release_id=#{a.id}")
    assert has_element?(detail, "#plugin-build-#{build.id}", r7["revision"])
    {:ok, skill, _} = live(conn, "/skills/browse/" <> URI.encode_www_form(r7["skill_id"]))
    assert has_element?(skill, "#skill-usage", "2 releases")
    skill |> form("#skill-usage-filter", %{"revision" => r7["revision"]}) |> render_change()
    assert has_element?(skill, "#skill-usage", "1 release")
    assert has_element?(skill, "#skill-builds-grid a[href*='#{a.id}']")
    refute has_element?(skill, "#skill-builds-grid a[href*='#{b.id}']")
  end

  @tag :tmp_dir
  test "ambiguous composition requires a choice and never echoes stored MCP values", %{
    conn: conn,
    tmp_dir: dir
  } do
    pin = review(dir, "seven")

    mcp = %{
      "$schema" => "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json",
      "mcpServers" => %{
        "manual" => %{
          "type" => "stdio",
          "command" => "echo",
          "env" => %{"TOKEN" => "sensitive-value"}
        }
      }
    }

    {:ok, a} = Craft.create(@manifest, [pin], [], %{mcp: mcp})
    {:ok, reused} = Plugins.import_archive(a.artifact)
    assert reused.id == a.id
    [first, _] = Builds.list(a.id)
    path = "/plugins/craft/#{a.plugin_id}/versions/new"
    {:ok, choose, _} = live(conn, path)
    assert has_element?(choose, "#craft-base")
    refute has_element?(choose, "#plugin-compose-form")
    {:ok, view, html} = live(conn, path <> "?release_id=#{a.id}&build_id=#{first.id}")
    refute html =~ "sensitive-value"
    view |> element("#craft-compare") |> render_click()
    assert has_element?(view, "#craft-comparison", "No files changed")
  end

  defp review(dir, resource) do
    path = Path.join(dir, "review.tar.gz")

    entries = [
      {~c"review/SKILL.md", "---\nname: review\ndescription: Review UI changes\n---\n\nReview."},
      {~c"review/assets/example", resource}
    ]

    :ok = :erl_tar.create(String.to_charlist(path), entries, [:compressed])
    {:ok, skill} = Backplane.Skills.Ingest.ingest(path)
    on_exit(fn -> Backplane.Skills.Blob.delete(skill.archive_ref) end)
    %{"skill_id" => skill.id, "revision" => skill.current_revision, "name" => "review"}
  end
end
