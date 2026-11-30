defmodule Backplane.Admin.PluginCraftConfigLiveTest do
  use Backplane.Admin.LiveCase, async: false
  alias Backplane.PluginProtocol.{Archive, Manifest}
  alias Backplane.Plugins

  @tag :tmp_dir
  test "the dedicated page composes a selected skill revision with a hosted MCP endpoint", %{
    conn: conn,
    tmp_dir: dir
  } do
    name = "craft-" <> String.replace(Ecto.UUID.generate(), "-", "")
    archive = Path.join(dir, "bundle.tar.gz")
    skill_md = "---\nname: #{name}\ndescription: A test skill\n---\n\nUse this skill."
    entries = [{String.to_charlist(name <> "/SKILL.md"), skill_md}]
    assert :ok = :erl_tar.create(String.to_charlist(archive), entries, [:compressed])
    {:ok, skill} = Backplane.Skills.Ingest.ingest(archive)
    on_exit(fn -> Backplane.Skills.Blob.delete(skill.archive_ref) end)

    pin = %{"skill_id" => skill.id, "name" => name, "revision" => skill.current_revision}
    {:ok, view, _html} = live(conn, "/plugins/craft/new")
    assert has_element?(view, "#plugin-craft-config h1", "Add plugin")
    refute has_element?(view, "dialog")
    assert has_element?(view, "#plugin-skill-revisions label", name)
    refute has_element?(view, "input[name='compose[publisher]']")
    assert has_element?(view, "#plugin-mcp-endpoints label", "Main MCP Hub")

    fields = %{
      "compose" => %{
        "name" => "with-skill",
        "skill_ids" => [skill.id],
        "mcp_endpoints" => ["__main__"]
      }
    }

    view |> form("#plugin-compose-form", fields) |> render_change()
    view |> element("#import-plugin-mode") |> render_click()
    view |> element("#compose-plugin-mode") |> render_click()
    assert has_element?(view, "#plugin-skill-revisions input[value='#{skill.id}'][checked]")
    assert has_element?(view, "#craft-mcp-__main__[checked]")

    view |> form("#plugin-compose-form") |> render_submit()
    assert_redirect(view, "/plugins/craft")
    [plugin] = Plugins.list_plugins()
    assert plugin.publisher == "local"
    [release] = Plugins.list_releases(plugin.id)
    assert release.provenance["composition"]["skills"] == [pin]
    assert {:ok, files} = Archive.unpack(release.artifact)
    assert files["skills/#{name}/SKILL.md"] == skill_md

    assert Formata.JSON.decode!(files["mcp.json"])["mcpServers"]["backplane"]["url"] ==
             Backplane.WebOrigins.api_url("/mcp")

    refute release.published_at

    updated = [{String.to_charlist(name <> "/SKILL.md"), skill_md <> " New revision."}]
    :ok = :erl_tar.create(String.to_charlist(archive), updated, [:compressed])
    {:ok, newer_skill} = Backplane.Skills.Ingest.ingest(archive)
    on_exit(fn -> Backplane.Skills.Blob.delete(newer_skill.archive_ref) end)
    refute newer_skill.current_revision == skill.current_revision

    {:ok, next, _} = live(conn, "/plugins/craft/#{plugin.id}/versions/new")
    assert has_element?(next, "#plugin-compose-form input[name='compose[name]'][readonly]")
    assert has_element?(next, "#plugin-skill-revisions input[value='#{skill.id}'][checked]")
    assert has_element?(next, "#craft-mcp-__main__[checked]")
    refute has_element?(next, "#import-plugin-mode")
    next |> form("#plugin-compose-form", %{"compose" => %{"version" => "2"}}) |> render_submit()
    assert_redirect(next, "/plugins/craft")
    [revised, original] = Plugins.list_releases(plugin.id)
    assert original.id == release.id
    assert revised.provenance["composition"]["skills"] == [pin]
    assert {:ok, retained_files} = Archive.unpack(revised.artifact)
    assert retained_files["skills/#{name}/SKILL.md"] == skill_md
  end

  test "archive imports ignore forged publisher and show a retryable identity conflict", %{
    conn: conn
  } do
    files = %{
      "plugin.json" =>
        Formata.JSON.encode!(%{"$schema" => Manifest.schema(), "name" => "existing"})
    }

    {:ok, _} = Plugins.import_files(files)
    {:ok, archive} = Archive.pack(files)
    {:ok, view, _} = live(conn, "/plugins/craft/new")
    view |> element("#import-plugin-mode") |> render_click()

    upload =
      file_input(view, "#plugin-upload-form", :archive, [
        %{name: "plugin.tar.gz", content: archive, type: "application/gzip"}
      ])

    render_upload(upload, "plugin.tar.gz")

    refute has_element?(view, "input[name='upload[publisher]']")
    render_submit(view, "upload", %{"upload" => %{"publisher" => "forged"}})
    assert has_element?(view, "#plugin-form-error", "already exists")
    assert has_element?(view, "#plugin-upload-form", "plugin.tar.gz")
    assert [plugin] = Plugins.list_plugins()
    assert plugin.publisher == "local"
  end

  test "selections survive searching, clearing the query and paging", %{conn: conn} do
    now = DateTime.utc_now()
    digest = String.duplicate("a", 64)
    version = "r-" <> digest

    skills =
      for i <- 1..26 do
        name = "entry-" <> String.pad_leading(to_string(i), 2, "0")

        %{
          id: name,
          slug: name,
          name: name,
          content: "Body",
          enabled: true,
          current_revision: version,
          inserted_at: now,
          updated_at: now
        }
      end

    Backplane.Repo.insert_all(Backplane.Skills.Skill, skills)

    revisions =
      for skill <- skills,
          do: %{
            skill_id: skill.id,
            revision: version,
            artifact_digest: "sha256:" <> digest,
            blob_ref: "sha256/" <> digest <> ".tar.gz",
            manifest: %{},
            published_at: now,
            inserted_at: now
          }

    Backplane.Repo.insert_all(Backplane.Skills.Revision, revisions)

    {:ok, view, _} = live(conn, "/plugins/craft/new")

    view
    |> form("#plugin-compose-form", %{"compose" => %{"skill_ids" => ["entry-01"]}})
    |> render_change()

    view |> element("#craft-skill-pagination button.pagination-next") |> render_click()
    assert has_element?(view, "input[type=hidden][value='entry-01']")
    assert has_element?(view, "#plugin-skill-revisions input[type=checkbox][value='entry-26']")

    view
    |> form("#plugin-compose-form", %{
      "compose" => %{"skill_ids" => ["entry-01", "entry-26"], "skill_query" => "entry-26"}
    })
    |> render_change()

    assert has_element?(view, "#craft-skill-count", "2 selected")
    assert has_element?(view, "#plugin-skill-revisions input[value='entry-26'][checked]")

    view
    |> form("#plugin-compose-form", %{"compose" => %{"skill_query" => ""}})
    |> render_change()

    assert has_element?(view, "#plugin-skill-revisions input[value='entry-01'][checked]")
    assert has_element?(view, "input[type=hidden][value='entry-26']")
    view |> element("#cancel-plugin-craft") |> render_click()
    assert_redirect(view, "/plugins/craft")
    assert Plugins.list_plugins() == []
  end

  test "a missing or synchronized plugin cannot open a version editor", %{conn: conn} do
    {:ok, source} =
      Plugins.create_source(%{name: "External", url: "https://github.com/example/plugins"})

    assert {:ok, external} =
             Plugins.import_files(
               %{
                 "plugin.json" =>
                   Formata.JSON.encode!(%{"$schema" => Manifest.schema(), "name" => "external"})
               },
               %{
                 source_id: source.id,
                 identity: "source:#{source.id}/external",
                 publisher: source.name
               }
             )

    for id <- [external.plugin_id, Ecto.UUID.generate()] do
      assert_error_sent(404, fn -> get(conn, "/plugins/craft/#{id}/versions/new") end)
    end
  end
end
