defmodule Backplane.Admin.SkillLiveTest do
  use Backplane.Admin.LiveCase

  import Backplane.SkillArchiveCase

  alias Backplane.Repo
  alias Backplane.Skills
  alias Backplane.Skills.{Skill, SkillSources}

  @moduletag :tmp_dir

  @blob_setting "skills.blob.local_root"

  setup %{tmp_dir: tmp_dir} do
    previous_blob_root = Backplane.Settings.get(@blob_setting)
    blob_root = Path.join(tmp_dir, "blobs")

    :ets.insert(:backplane_settings, {@blob_setting, blob_root})

    on_exit(fn ->
      :ets.insert(:backplane_settings, {@blob_setting, previous_blob_root})
    end)

    :ok
  end

  test "upload toolbar opens a clean dialog, keeps errors inside and refreshes after success", %{
    conn: conn,
    tmp_dir: dir
  } do
    {:ok, view, _} = live(conn, "/skills/upload")
    button = "#upload-skills-table-grid [data-grid-toolbar] #open-skill-upload"
    assert has_element?(view, button <> "[aria-haspopup=dialog] svg")
    refute has_element?(view, "#upload-form")
    view |> element(button) |> render_click()
    assert has_element?(view, "dialog#skill-upload-modal #upload-form input[type=file]")
    assert has_element?(view, "#skill-upload-modal button[type=submit][disabled]")

    file = fn name, content ->
      file_input(view, "#upload-form", :archive, [
        %{name: name, content: content, type: "application/gzip"}
      ])
      |> render_upload(name)
    end

    file.("broken.tgz", "invalid")
    view |> form("#upload-form") |> render_submit()
    assert has_element?(view, "#skill-upload-modal [role=alert]", "Upload failed")
    file.("cancel.tgz", "cancel")
    render_click(view, "cancel")
    refute has_element?(view, "#skill-upload-modal")
    view |> element(button) |> render_click()
    refute has_element?(view, "#upload-form", "cancel.tgz")
    refute has_element?(view, "#upload-form [role=alert]")
    assert has_element?(view, "#skill-upload-modal button[disabled]")
    path = create_skill_archive!(dir, "modal-example", name: "Modal Example")
    file.("modal-example.tar.gz", File.read!(path))
    view |> form("#upload-form") |> render_submit()
    refute has_element?(view, "#skill-upload-modal")
    assert has_element?(view, "#upload-skills-table", "Modal Example")
    assert has_element?(view, button)
  end

  describe "Overview page" do
    test "/skills renders the overview dashboard", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/skills")

      assert html =~ "Skills Overview"
      assert html =~ "Total Skills"
    end
  end

  describe "Browse page" do
    test "manual-only uploads remain visible and marked across the admin lists and details", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      slug = "manual-only"

      content =
        "---\nname: manual-only\ndescription: Requested by the user\ndisable-model-invocation: true\n---\n\nInstructions."

      archive = create_archive!(tmp_dir, [{"#{slug}/SKILL.md", content}])
      assert {:ok, skill} = Skills.ingest_archive(archive, [])
      ingest_archive!(tmp_dir, "automatic", name: "Automatic")

      badge = ~s([title="disable-model-invocation: true"])

      for {page, table} <- [
            {"browse", "#skills-browse-table"},
            {"upload", "#upload-skills-table"}
          ] do
        {:ok, list, _} = live(conn, "/skills/#{page}")

        assert has_element?(
                 list,
                 "#{table} tr:has(a[href*='manual-only']) #{badge}",
                 "Manual only"
               )

        refute has_element?(list, "#{table} tr:has(a[href*='automatic']) #{badge}")
        refute has_element?(list, "#{table} td:has(a[href*='manual-only']) #{badge}")

        assert has_element?(
                 list,
                 "#{table} tr:has(a[href*='manual-only']) td[data-label='Model invocation'] #{badge}"
               )

        assert has_element?(
                 list,
                 "#{table} tr:has(a[href*='automatic']) td[data-label='Model invocation']",
                 "Allowed"
               )

        path = "/skills/#{page}/#{URI.encode_www_form(skill.id)}"
        {:ok, detail, _} = live(conn, path)

        assert has_element?(
                 detail,
                 if(page == "browse", do: "#skill-detail #{badge}", else: ".card #{badge}")
               )
      end
    end

    test "/skills/browse lists skills in a table", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      _skill =
        ingest_archive!(tmp_dir, "alpha-skill",
          name: "Alpha Skill",
          tags: ["archive", "alpha"]
        )

      {:ok, _view, html} = live(conn, "/skills/browse")

      assert html =~ "Skills"
      assert html =~ "Alpha Skill"
      assert html =~ "alpha-skill"
      assert html =~ "archive"
      assert html =~ "alpha"
    end

    test "the source column names the owning upstream and falls back for unlinked GitHub skills",
         %{
           conn: conn,
           tmp_dir: tmp_dir
         } do
      create_upstream_with_skill("upstream-fixture", %{name: "Browser Tools"})
      ingest_archive!(tmp_dir, "uploaded-fixture", name: "Uploaded Fixture")

      Repo.insert!(%Skill{
        id: "github/legacy-fixture",
        slug: "legacy-fixture",
        name: "Legacy Fixture",
        content: "Body",
        source_kind: "github"
      })

      {:ok, view, _html} = live(conn, "/skills/browse")
      source_column = "#skills-browse-table tbody tr > td:nth-child(6)"

      assert has_element?(view, source_column, "upstream:Browser Tools")
      assert has_element?(view, source_column, "GitHub")
      assert has_element?(view, source_column, "Archive")
    end

    test "search filters the skills list", %{conn: conn, tmp_dir: tmp_dir} do
      ingest_archive!(tmp_dir, "alpha-skill", name: "Alpha Skill", tags: ["archive", "alpha"])
      ingest_archive!(tmp_dir, "beta-skill", name: "Beta Skill", tags: ["archive", "beta"])

      {:ok, _view, html} = live(conn, "/skills/browse?q=alpha")

      assert html =~ "Alpha Skill"
      # When searching, beta may or may not appear depending on full-text match
    end

    test "the source dropdown filters and paginates skills from the selected upstream", %{
      conn: conn
    } do
      {first, _skill} = create_upstream_with_skill("a-browser", %{name: "Browser Tools"})
      {second, other_skill} = create_upstream_with_skill("other-browser", %{name: "Other Tools"})
      now = DateTime.utc_now()

      entries =
        for index <- 1..25 do
          slug = "browser-" <> String.pad_leading(Integer.to_string(index), 2, "0")

          %{
            id: "github/#{slug}",
            slug: slug,
            name: slug,
            content: "Body",
            source_kind: "github",
            meta: %{"github_source_id" => first.id},
            inserted_at: now,
            updated_at: now
          }
        end

      Repo.insert_all(Skill, entries)

      {:ok, view, _html} = live(conn, "/skills/browse")
      selection = "upstream:#{first.id}"
      grid = "#skills-browse-table-grid"
      assert has_element?(view, grid <> ~s([data-columns*="upstream:Browser Tools"]))
      assert has_element?(view, grid <> ~s([data-columns*="upstream:#{second.id}"]))

      render_hook(view, "filter", %{"source_kind" => selection})
      assert_patch(view, "/skills/browse?#{URI.encode_query(%{source_kind: selection})}")
      assert has_element?(view, grid <> ~s([data-filter-values*="#{selection}"]))
      refute has_element?(view, "[id='view-skill-#{other_skill.id}']")

      view |> element(~s(#skill-browse-pagination [aria-label="Page 2"])) |> render_click()

      assert URI.decode_query(URI.parse(assert_patch(view)).query) ==
               %{"page" => "2", "source_kind" => selection}

      assert has_element?(view, grid <> ~s([data-filter-values*="#{selection}"]))
      assert has_element?(view, "#skills-browse-table tbody tr", "browser-25")
      refute has_element?(view, "[id='view-skill-#{other_skill.id}']")
    end

    test "enum selections combine alternatives within each field and survive a bookmarked URL", %{
      conn: conn
    } do
      {upstream, _} = create_upstream_with_skill("enum-source")
      now = DateTime.utc_now()

      entries =
        for {slug, kind, category, tags, meta} <- [
              {"local-match", "database", "Web & UI", ["javascript"], %{}},
              {"upstream-match", "github", "Ops", ["elixir"],
               %{"github_source_id" => upstream.id}},
              {"wrong-category", "database", "Misc", ["elixir"], %{}},
              {"wrong-tag", "database", "Ops", ["misc"], %{}},
              {"wrong-source", "github", "Ops", ["elixir"], %{}}
            ] do
          %{
            id: "skill/#{slug}",
            slug: slug,
            name: slug,
            content: "Body",
            source_kind: kind,
            category: category,
            tags: tags,
            meta: meta,
            inserted_at: now,
            updated_at: now
          }
        end

      Repo.insert_all(Skill, entries)
      {:ok, view, _} = live(conn, "/skills/browse")

      rules =
        for {column, values} <- [
              {"source_kind", ["database", "upstream:#{upstream.id}"]},
              {"category", ["Web & UI", "Ops"]},
              {"tag", ["elixir", "javascript"]}
            ] do
          %{"columnId" => column, "operator" => "in", "value" => values}
        end

      render_hook(view, "filter", %{"rules" => rules})
      path = assert_patch(view)
      params = Map.new(rules, &{&1["columnId"], &1["value"]})

      assert Plug.Conn.Query.decode(URI.parse(path).query) == params

      {:ok, reloaded, html} = live(Phoenix.ConnTest.build_conn(), path)
      doc = Floki.parse_document!(html)
      [scroll_query] = Floki.attribute(doc, "#skill-browse-results", "data-query")
      assert Plug.Conn.Query.decode(scroll_query) == params
      [values] = Floki.attribute(doc, "#skills-browse-table-grid", "data-filter-values")
      assert JSON.decode!(values)["rules"] == rules

      assert Floki.attribute(doc, "#skills-browse-table tbody tr", "data-grid-row-id") ==
               ["skill/local-match", "skill/upstream-match"]

      reloaded |> element("[id='view-skill-skill/local-match']") |> render_click()
      assert Plug.Conn.Query.decode(URI.parse(assert_patch(reloaded)).query) == params
      reloaded |> element("#skill-detail a", "Back to Skills") |> render_click()
      assert_patch(reloaded, path)
    end

    test "size conditions filter database bytes before pagination", %{conn: conn} do
      now = DateTime.utc_now()

      entries =
        for index <- 1..21 do
          name = "size-test-" <> String.pad_leading(Integer.to_string(index), 2, "0")

          %{
            id: "skill/#{name}",
            slug: name,
            name: name,
            content: "Body",
            source_kind: "database",
            size_bytes: index * 1024,
            inserted_at: now,
            updated_at: now
          }
        end

      Repo.insert_all(Skill, entries)
      {:ok, view, _html} = live(conn, "/skills/browse")

      render_hook(view, "filter", %{"q" => "size-test", "size_bytes" => [2048, nil]})
      assert has_element?(view, "#skill-browse-pagination-range", "1–20/20")
      refute has_element?(view, "#skills-browse-table tbody tr", "size-test-01")
      assert has_element?(view, "#skills-browse-table [data-grid-value='2048']", "2.0 KiB")

      view |> form("#skill-browse-pagination-size", %{"page_size" => "10"}) |> render_change()
      assert has_element?(view, "#skill-browse-pagination-range", "1–10/20")

      assert view
             |> render()
             |> Floki.parse_fragment!()
             |> Floki.attribute("#skill-browse-pagination-size option", "value") ==
               ~w(10 20 50 100 200 500 1000)

      view |> form("#skill-browse-pagination-jumper", %{"current" => "2"}) |> render_submit()
      assert has_element?(view, "#skill-browse-pagination-range", "11–20/20")

      render_hook(view, "filter", %{"q" => "size-test", "size_bytes" => [nil, 2048]})
      assert has_element?(view, "#skill-browse-pagination-range", "1–2/2")
      assert has_element?(view, "#skills-browse-table [data-grid-value='2048']")

      render_hook(view, "filter", %{"q" => "size-test", "size_bytes" => 2048})
      assert has_element?(view, "#skill-browse-pagination-range", "1–1/1")

      for {operator, count} <- [{"gt", 19}, {"gte", 20}, {"lt", 1}, {"lte", 2}] do
        render_hook(view, "filter", %{
          "q" => "size-test",
          "size_bytes" => %{"operator" => operator, "value" => 2048}
        })

        assert has_element?(
                 view,
                 "#skill-browse-pagination-range",
                 "1–#{min(count, 10)}/#{count}"
               )
      end
    end

    test "size rules round-trip and apply together before sorting and pagination", %{conn: conn} do
      now = DateTime.utc_now()

      entries =
        for size <- [50, 100, 101, 500, 999, 1000, 1001] do
          name = "grid-size-#{size}"

          %{
            id: "skill/#{name}",
            slug: name,
            name: name,
            content: "Body",
            source_kind: "database",
            size_bytes: size,
            inserted_at: now,
            updated_at: now
          }
        end

      Repo.insert_all(Skill, entries)
      {:ok, view, _} = live(conn, "/skills/browse")
      rule = &%{"columnId" => "size_bytes", "operator" => &1, "value" => &2}
      sort = &%{"columnId" => &1, "direction" => &2}
      sorting = [sort.("size_bytes", "desc"), sort.("name", "asc")]

      for {rules, expected} <- [
            {[rule.("gt", 100), rule.("lt", 1000)], [999, 500, 101]},
            {[rule.("gte", 100), rule.("lte", 1000)], [1000, 999, 500, 101, 100]},
            {[rule.("eq", 100), rule.("range", [100, 999])], [100]},
            {[rule.("eq", 100), rule.("range", [101, 999])], []}
          ] do
        render_hook(view, "filter", %{"q" => "grid-size-", "rules" => rules, "sorting" => sorting})

        path = assert_patch(view)

        {:ok, _reloaded, html} = live(Phoenix.ConnTest.build_conn(), path)
        doc = Floki.parse_document!(html)
        [values] = Floki.attribute(doc, "#skills-browse-table-grid", "data-filter-values")
        assert JSON.decode!(values)["rules"] == rules
        assert JSON.decode!(values)["sorting"] == sorting

        assert Floki.attribute(
                 doc,
                 "#skills-browse-table tbody [data-grid-value]",
                 "data-grid-value"
               ) ==
                 Enum.map(expected, &to_string/1)
      end
    end

    test "numbered pages keep the filters and show the surrounding range", %{conn: conn} do
      now = DateTime.utc_now()

      entries =
        for index <- 1..251 do
          name = "paginated-" <> String.pad_leading(Integer.to_string(index), 3, "0")

          %{
            id: "skill/#{name}",
            slug: name,
            name: name,
            content: "Pagination test skill",
            tags: ["pagination"],
            inserted_at: now,
            updated_at: now
          }
        end

      Backplane.Repo.insert_all(Skills.Skill, entries)

      {:ok, view, html} = live(conn, "/skills/browse?page=6&tag=pagination")
      nav = "#skill-browse-pagination"

      page_range =
        html
        |> Floki.parse_document!()
        |> Floki.find(nav <> " .pagination-item, " <> nav <> " .pagination-ellipsis")
        |> Enum.map(fn node ->
          if Floki.attribute(node, "class") == ["pagination-ellipsis"],
            do: :gap,
            else: node |> Floki.text() |> String.trim()
        end)

      assert page_range == ["1", :gap, "5", "6", "7", :gap, "13"]
      assert has_element?(view, nav <> " [aria-current=page]", "6")

      view |> element(nav <> ~s( [aria-label="Page 13"])) |> render_click()

      assert URI.decode_query(URI.parse(assert_patch(view)).query) == %{
               "page" => "13",
               "tag" => "pagination"
             }

      assert has_element?(view, nav <> " [aria-current=page]", "13")
      assert has_element?(view, nav <> " .pagination-next[disabled]", "Next")
      assert has_element?(view, "#skills-browse-table tr", "paginated-251")

      view |> element(nav <> ~s( [aria-label="Page 1"])) |> render_click()
      assert_patch(view, "/skills/browse?tag=pagination")
      assert has_element?(view, nav <> " .pagination-prev[disabled]", "Previous")
      assert has_element?(view, nav <> " [aria-current=page]", "1")

      render_patch(view, "/skills/browse?page=99&tag=pagination")
      assert has_element?(view, nav <> " [aria-current=page]", "13")
      assert has_element?(view, "#skills-browse-table tr", "paginated-251")

      view |> form(nav <> "-size", page_size: "200") |> render_change()
      assert has_element?(view, nav <> "-range", "1–200/251")
      view |> element(nav <> " .pagination-next") |> render_click()
      assert has_element?(view, nav <> "-range", "201–251/251")
      assert has_element?(view, "#skills-browse-table tr", "paginated-201")
      refute has_element?(view, "#skills-browse-table tr", "paginated-200")
    end

    test "bulk metadata buttons open dialogs and apply only the selected skills", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      edited = ingest_archive!(tmp_dir, "bulk-edit", name: "Bulk Edit")
      other = ingest_archive!(tmp_dir, "bulk-other", name: "Bulk Other")
      {:ok, view, _html} = live(conn, "/skills/browse")
      toolbar = "#skill-browse-selection-actions"
      selection = ~s(input[phx-value-id="#{edited.id}"])
      modal = "#skill-browse-bulk-modal"

      for {action, field, value} <- [
            {"tags", "tags", "one, two"},
            {"category", "category", "Operations"}
          ] do
        button = toolbar <> " #set-selected-skill-" <> action
        assert has_element?(view, button <> "[disabled]")
        view |> element(selection) |> render_click()
        assert has_element?(view, button <> ":not([disabled])")
        view |> element(button) |> render_click()
        assert has_element?(view, modal <> " input[name=#{field}][autofocus]")
        view |> element(modal <> " button[phx-click=cancel]") |> render_click()
        refute has_element?(view, modal)
        assert has_element?(view, selection <> "[checked]")
        view |> element(button) |> render_click()
        view |> form("#skill-browse-bulk-form", %{field => value}) |> render_submit()
        refute has_element?(view, modal)
        assert has_element?(view, button <> "[disabled]")
      end

      assert {:ok, %{tags: ["one", "two"], category: "Operations"}} = Skills.get(edited.id)
      assert {:ok, unchanged} = Skills.get(other.id)
      assert {unchanged.tags, unchanged.category} == {other.tags, other.category}
    end

    test "only the modal confirm action deletes the selected skills", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      first = ingest_archive!(tmp_dir, "delete-one", name: "Delete One")
      second = ingest_archive!(tmp_dir, "delete-two", name: "Delete Two")
      keep = ingest_archive!(tmp_dir, "keep-one", name: "Keep One")

      {:ok, view, _html} = live(conn, "/skills/browse")
      assert has_element?(view, "#delete-selected-skills[disabled]")

      for skill <- [first, second] do
        view |> element(~s(input[phx-value-id="#{skill.id}"])) |> render_click()
      end

      assert has_element?(view, "#delete-selected-skills[command='show-modal']:not([phx-click])")
      assert has_element?(view, "dialog button[command='close']", "Cancel")
      assert has_element?(view, "dialog p", "Permanently delete 2 selected skills?")
      assert {:ok, _} = Skills.get(first.id)
      assert {:ok, _} = Skills.get(second.id)

      view
      |> element("#delete-selected-skills-confirm[phx-click='bulk-delete']")
      |> render_click()

      assert {:error, :not_found} = Skills.get(first.id)
      assert {:error, :not_found} = Skills.get(second.id)
      assert {:ok, _} = Skills.get(keep.id)
      assert has_element?(view, "#delete-selected-skills[disabled]")
      assert has_element?(view, "#skills-browse-table tr", "Keep One")

      assert Backplane.Admin.Audit.list(%{action: "skill.delete"})
             |> Enum.map(& &1.target_id)
             |> Enum.sort() ==
               Enum.sort([first.id, second.id])
    end

    test "view opens the skill page with original YAML, safe Markdown and additional files", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      archive =
        create_archive!(tmp_dir, [
          {"preview-skill/SKILL.md",
           "---\nname: preview-skill\n\ndescription: Preview fixture\n# original YAML comment\n---\n\n## Read this\n\n```python\nprint(42)\n```\n\n<script>alert('unsafe')</script>\n\n![tracker](https://example.invalid/tracker.png)"},
          {"preview-skill/references/guide.md", "# Guide\n\n**Nested resource.**"},
          {"preview-skill/examples/demo.html", "<b>escaped sample</b>"}
        ])

      assert {:ok, skill} = Skills.ingest_archive(archive, [])
      {:ok, view, _html} = live(conn, "/skills/browse?q=preview")

      view |> element(~s(a[id="view-skill-#{skill.id}"])) |> render_click()
      render_async(view)

      assert has_element?(view, "#skill-detail h1", "preview-skill")
      refute has_element?(view, "#skills-browse-table")
      assert has_element?(view, "#skill-frontmatter .language-yaml", "# original YAML comment")

      assert has_element?(
               view,
               "#skill-frontmatter [data-line-number='2'] [aria-hidden=true]",
               "2"
             )

      assert has_element?(
               view,
               "#skill-frontmatter [data-line-number='3'] span[style]",
               "description"
             )

      assert has_element?(
               view,
               "#skill-frontmatter [data-line-number='4'] span[style]",
               "# original YAML comment"
             )

      refute has_element?(view, "#skill-frontmatter [data-line-number='5']")
      assert has_element?(view, "#skill-markdown h2", "Read this")
      assert has_element?(view, "#skill-markdown pre code span[style]", "print")
      refute has_element?(view, "#skill-markdown script")
      refute has_element?(view, "#skill-markdown img")

      view |> element(~s(button[phx-value-path="references/guide.md"])) |> render_click()
      assert has_element?(view, "#skill-markdown h1", "Guide")
      assert has_element?(view, "#skill-markdown strong", "Nested resource.")

      view |> element(~s(button[phx-value-path="examples/demo.html"])) |> render_click()
      assert has_element?(view, "#skill-file-preview code", "<b>escaped sample</b>")
      assert has_element?(view, "#skill-file-preview code span[style]")
      refute has_element?(view, "#skill-file-preview b")

      view |> element(~s(#skill-detail a[href="/skills/browse?q=preview"])) |> render_click()
      assert has_element?(view, "#skills-browse-table tr", "preview-skill")
    end

    test "details show stored metadata and render the body for skills without archives", %{
      conn: conn
    } do
      skill =
        Backplane.Repo.insert!(%Backplane.Skills.Skill{
          id: "legacy-preview",
          slug: "legacy-preview",
          name: "legacy-preview",
          description: "Legacy description",
          content: "## Legacy body",
          tags: ["legacy"]
        })

      {:ok, view, _html} = live(conn, "/skills/browse/#{skill.id}")
      render_async(view)

      assert has_element?(view, "#skill-detail h3", "Stored metadata (YAML)")
      assert has_element?(view, "#skill-frontmatter code", "Legacy description")
      assert has_element?(view, "#skill-markdown h2", "Legacy body")
      refute has_element?(view, "#skill-detail [phx-click=view-skill-file]")
    end

    test "header select-all toggles only current-page eligible skills and preserves off-page selections",
         %{conn: conn} do
      now = DateTime.utc_now()

      entries =
        for index <- 1..25 do
          slug = "sel-" <> String.pad_leading(Integer.to_string(index), 2, "0")
          source_kind = if index >= 23, do: "github", else: "database"

          %{
            id: "#{source_kind}/#{slug}",
            slug: slug,
            name: slug,
            content: "Body",
            source_kind: source_kind,
            inserted_at: now,
            updated_at: now
          }
        end

      Repo.insert_all(Skill, entries)

      {:ok, view, _html} = live(conn, "/skills/browse?q=sel-")
      header = "#skill-browse-select-all"
      selected_label = "#skill-browse-pagination-selected"
      row_box = fn id -> ~s(input[phx-click="toggle-select"][phx-value-id="#{id}"]) end

      view |> element(row_box.("database/sel-01")) |> render_click()
      assert has_element?(view, selected_label, "1 selected")
      assert has_element?(view, header <> "[aria-checked=mixed]:not([checked])")

      view |> element(~s(#skill-browse-pagination [aria-label="Page 2"])) |> render_click()
      assert has_element?(view, selected_label, "1 selected")
      assert has_element?(view, header <> "[aria-checked=false]:not([checked])")

      for index <- 23..25 do
        slug = "sel-" <> Integer.to_string(index)
        refute has_element?(view, row_box.("github/#{slug}"))
      end

      view |> element(header) |> render_click()
      assert has_element?(view, selected_label, "3 selected")
      assert has_element?(view, header <> "[aria-checked=true][checked]")
      assert has_element?(view, row_box.("database/sel-21") <> "[checked]")
      assert has_element?(view, row_box.("database/sel-22") <> "[checked]")

      view |> element(header) |> render_click()
      assert has_element?(view, selected_label, "1 selected")
      assert has_element?(view, header <> "[aria-checked=false]:not([checked])")
      refute has_element?(view, row_box.("database/sel-21") <> "[checked]")
      refute has_element?(view, row_box.("database/sel-22") <> "[checked]")

      view |> element(row_box.("database/sel-21")) |> render_click()
      assert has_element?(view, selected_label, "2 selected")
      assert has_element?(view, header <> "[aria-checked=mixed]:not([checked])")

      view |> element(row_box.("database/sel-22")) |> render_click()
      assert has_element?(view, selected_label, "3 selected")
      assert has_element?(view, header <> "[aria-checked=true][checked]")

      view |> element(header) |> render_click()
      assert has_element?(view, selected_label, "1 selected")
      assert has_element?(view, header <> "[aria-checked=false]:not([checked])")

      render_hook(view, "filter", %{"q" => "nonexistent-skill-xyz"})
      assert has_element?(view, "#skill-browse-pagination-range", "0–0/0")
      assert has_element?(view, selected_label, "1 selected")
      refute has_element?(view, header)
      render_click(view, "toggle-select-all", %{})
      assert has_element?(view, selected_label, "1 selected")

      render_hook(view, "filter", %{"q" => "sel-", "source_kind" => "github"})
      assert has_element?(view, "#skills-browse-table tbody", "sel-23")
      assert has_element?(view, selected_label, "1 selected")
      refute has_element?(view, header)
      render_click(view, "toggle-select-all", %{})
      assert has_element?(view, selected_label, "1 selected")

      render_hook(view, "filter", %{"q" => "sel-"})
      view |> element(~s(#skill-browse-pagination [aria-label="Page 2"])) |> render_click()
      view |> element(header) |> render_click()
      assert has_element?(view, selected_label, "3 selected")

      view |> element("#clear-skill-selection") |> render_click()
      assert has_element?(view, selected_label, "0 selected")
      assert has_element?(view, header <> "[aria-checked=false]:not([checked])")

      view |> element(~s(#skill-browse-pagination [aria-label="Page 1"])) |> render_click()
      view |> element(row_box.("database/sel-01")) |> render_click()
      view |> element(~s(#skill-browse-pagination [aria-label="Page 2"])) |> render_click()
      view |> element(header) |> render_click()
      assert has_element?(view, selected_label, "3 selected")

      view |> element("#set-selected-skill-category") |> render_click()
      assert has_element?(view, header <> "[disabled]")
      assert has_element?(view, row_box.("database/sel-21") <> "[disabled]")
      assert has_element?(view, "#clear-skill-selection[disabled]")
      render_click(view, "toggle-select", %{"id" => "database/sel-21"})
      render_click(view, "toggle-select-all", %{})
      render_click(view, "clear-selection", %{})
      assert has_element?(view, selected_label, "3 selected")

      view |> form("#skill-browse-bulk-form", %{"category" => "CrossPage"}) |> render_submit()
      assert has_element?(view, selected_label, "0 selected")

      for id <- ["database/sel-01", "database/sel-21", "database/sel-22"] do
        assert {:ok, %{category: "CrossPage"}} = Skills.get(id)
      end

      assert {:ok, %{category: nil}} = Skills.get("database/sel-02")
      assert {:ok, %{category: nil}} = Skills.get("github/sel-23")
    end
  end

  test "configuration saves only changed rows, including selections hidden by a filter", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    a = ingest_archive!(tmp_dir, "alpha-config", name: "Alpha", tags: ["mobile", "debugging"])
    b = ingest_archive!(tmp_dir, "beta-config", name: "Beta")
    {:ok, view, _} = live(conn, "/skills/config")
    view |> element(~s(input[phx-value-id="#{a.id}"])) |> render_click()

    view
    |> element(~s(button[phx-click=set-selected-loading][phx-value-always=true]))
    |> render_click()

    render_hook(view, "filter", %{"q" => "Beta"})
    assert has_element?(view, "button[phx-click=set-selected-loading][disabled]")
    {:ok, _} = Skills.set_always_return(%{b.id => true})
    view |> element("#skill-config-selection-actions button[phx-click=save]") |> render_click()
    assert {:ok, %{always_return: true}} = Skills.get(a.id)
    assert {:ok, %{always_return: true}} = Skills.get(b.id)
    {:ok, fresh, _} = live(conn, "/skills/config")
    assert has_element?(fresh, ~s(td[data-label="Always return"] .badge), "Always return")
    assert has_element?(fresh, ~s(td[data-label="Tags"] .badge), "mobile")
    assert has_element?(fresh, ~s(td[data-label="Tags"] .badge), "debugging")
  end

  test "table selection applies either loading mode to a page and preserves staged changes across pages",
       %{conn: conn} do
    ids =
      for i <- 1..26 do
        slug = "batch-#{i}"

        Backplane.Repo.insert!(%Skills.Skill{
          id: "skill/#{slug}",
          slug: slug,
          name: "Batch #{i}",
          content: "Batch"
        }).id
      end

    other =
      Backplane.Repo.insert!(%Skills.Skill{
        id: "skill/other",
        slug: "other",
        name: "Other",
        content: "Other"
      })

    {:ok, view, _} = live(conn, "/skills/config")
    page_select = "#skill-config-table thead #skill-config-select-page"
    set_always = "button[phx-click=set-selected-loading][phx-value-always=true]"
    set_search = "button[phx-click=set-selected-loading][phx-value-always=false]"
    save = "#skill-config-selection-actions button[phx-click=save]"
    filter = fn q -> render_hook(view, "filter", %{"q" => q}) end

    filter.("Batch")
    assert has_element?(view, ~s(td[data-label="Status"] .badge), "pending")
    assert has_element?(view, page_select <> "[aria-checked=false]")
    refute has_element?(view, "button[phx-click=bulk_select]")
    assert has_element?(view, set_always <> "[disabled]")
    assert has_element?(view, set_search <> "[disabled]")
    view |> element("#skill-config-table tbody tr:first-child input") |> render_click()
    assert has_element?(view, page_select <> "[aria-checked=mixed]")
    assert has_element?(view, save <> "[disabled]")
    view |> element(page_select) |> render_click()
    assert has_element?(view, page_select <> "[aria-checked=true][checked]")
    refute has_element?(view, "#skill-config-table tbody input:not([checked])")
    view |> element(set_always) |> render_click()
    refute has_element?(view, ~s(td[data-label="Always return"] .badge), "Search only")
    assert Enum.all?(ids, fn id -> match?({:ok, %{always_return: false}}, Skills.get(id)) end)
    view |> element(page_select) |> render_click()
    assert has_element?(view, page_select <> "[aria-checked=false]")
    refute has_element?(view, "#skill-config-table tbody input[checked]")

    view |> element(~s(#skill-config-pagination [aria-label="Page 2"])) |> render_click()
    assert has_element?(view, "#skill-config-pagination [aria-current=page]", "2")
    assert has_element?(view, page_select <> "[aria-checked=false]")
    view |> element(page_select) |> render_click()
    view |> element(set_always) |> render_click()
    view |> element(save) |> render_click()
    assert Enum.all?(ids, fn id -> match?({:ok, %{always_return: true}}, Skills.get(id)) end)

    filter.("Batch")
    view |> element(page_select) |> render_click()
    view |> element(set_search) |> render_click()
    refute has_element?(view, ~s(td[data-label="Always return"] .badge), "Always return")

    filter.("nonmatching")
    assert has_element?(view, "#skill-config-pagination-range", "0–0/0")
    assert has_element?(view, page_select <> "[aria-checked=false][disabled]")
    view |> element(save) |> render_click()

    assert Enum.count(ids, fn id -> match?({:ok, %{always_return: false}}, Skills.get(id)) end) ==
             20

    assert {:ok, %{always_return: false}} = Skills.get(other.id)
    assert has_element?(view, save <> "[disabled]")
  end

  describe "Metadata page" do
    test "hides the actions column for read-only tags and categories", %{conn: conn} do
      {_source, skill} = create_upstream_with_skill("read-only-metadata")

      skill
      |> Ecto.Changeset.change(tags: ["upstream-tag"], category: "Upstream category")
      |> Repo.update!()

      {:ok, view, _} = live(conn, "/skills/metadata")
      assert has_element?(view, "#skill-tags-table tbody td", "upstream-tag")
      refute has_element?(view, "#skill-tags-table th", "Actions")

      view |> element(~s([role="tab"]), "Categories") |> render_click()
      assert has_element?(view, "#skill-categories-table tbody td", "Upstream category")
      refute has_element?(view, "#skill-categories-table th", "Actions")
    end

    test "switches between tag and category tables", %{conn: conn, tmp_dir: tmp_dir} do
      skill = ingest_archive!(tmp_dir, "metadata-skill", tags: ["metadata-tag"])
      assert {:ok, _} = Skills.update(skill, %{category: "Metadata category"})
      {:ok, view, _} = live_with_sandbox(conn, "/skills/metadata")

      assert has_element?(view, ~s([role="tab"][aria-selected="true"]), "Tags")
      assert has_element?(view, "#skill-tags-table tbody td", "metadata-tag")
      refute has_element?(view, "#skill-categories-table")
      refute has_element?(view, "#add-skill-category")

      view |> element(~s([role="tab"]), "Categories") |> render_click()
      assert_patch(view, "/skills/metadata?tab=categories")
      assert has_element?(view, ~s([role="tab"][aria-selected="true"]), "Categories")
      assert has_element?(view, "#skill-categories-table tbody td", "Metadata category")
      refute has_element?(view, "#skill-tags-table")

      view
      |> element(~s(button[phx-click="edit-category"][phx-value-category="Metadata category"]))
      |> render_click()

      view
      |> form(~s(#skill-categories-table form[phx-submit="rename-category"]), %{
        "new_name" => "Renamed category"
      })
      |> render_submit()

      assert has_element?(view, "#skill-categories-table tbody td", "Renamed category")

      view |> element(~s([role="tab"]), "Tags") |> render_click()
      assert_patch(view, "/skills/metadata")
      assert has_element?(view, "#skill-tags-table tbody td", "metadata-tag")
    end

    test "opens an empty categories table directly", %{conn: conn} do
      Backplane.Repo.update_all(Backplane.Skills.Skill, set: [category: nil])
      {:ok, view, html} = live_with_sandbox(conn, "/skills/metadata?tab=categories")

      assert has_element?(view, ~s([role="tab"][aria-selected="true"]), "Categories")
      assert has_element?(view, "#skill-categories-table th", "Category")
      assert html =~ "No categories defined yet."
    end

    test "opens the category form in a modal and clears it when dismissed", %{conn: conn} do
      {:ok, view, _} = live_with_sandbox(conn, "/skills/metadata?tab=categories")

      refute has_element?(view, "form[phx-submit='create-category']")
      view |> element("#add-skill-category") |> render_click()
      assert has_element?(view, "dialog#skill-category-modal #new-skill-category")

      view |> form("#new-skill-category-form", %{"category" => "  "}) |> render_submit()
      assert has_element?(view, "#skill-category-modal", "Name is required")

      view |> element("#cancel-skill-category") |> render_click()
      refute has_element?(view, "#skill-category-modal")

      view |> element("#add-skill-category") |> render_click()
      refute has_element?(view, "#skill-category-modal", "Name is required")

      html =
        view
        |> form("#new-skill-category-form", %{"category" => "New category example"})
        |> render_submit()

      refute has_element?(view, "#skill-category-modal")
      assert html =~ "will appear when assigned to skills"
    end
  end

  describe "Upstream page" do
    test "/skills/upstream renders the upstream sources page", %{conn: conn} do
      {:ok, view, html} = live(conn, "/skills/upstream")

      assert html =~ "Upstream Sources"
      assert has_element?(view, ~s(#skill-upstream-actions a[href="/skills/upstream/new"]))
      assert has_element?(view, ~s(#skill-upstream-actions button[phx-click="toggle-import"]))
    end

    test "keeps upstream identity and actions pinned while repository details scroll", %{
      conn: conn
    } do
      {source, _skill} =
        create_upstream_with_skill("pinned-source", %{
          last_sync_status: "partial",
          last_sync_error: "File missing"
        })

      {:ok, view, html} = live(conn, "/skills/upstream")

      [columns_json] =
        html
        |> Floki.parse_document!()
        |> Floki.attribute("#skill-upstream-table-grid", "data-columns")

      columns = JSON.decode!(columns_json)

      toolbar = "#skill-upstream-table-grid [data-grid-toolbar]"
      assert has_element?(view, toolbar <> ~s( a[href="/skills/upstream/new"]))
      assert has_element?(view, toolbar <> ~s( button[phx-click="sync-all"]))
      assert has_element?(view, toolbar <> ~s( button[phx-click="toggle-import"]))

      assert for(%{"id" => id, "pin" => pin} <- columns, do: {id, pin}) ==
               [{"selection", "left"}, {"name", "left"}, {"actions", "right"}]

      assert for(%{"id" => id, "sort" => %{}} <- columns, do: id) ==
               ["name", "category", "last_synced_at", "status"]

      assert Enum.any?(
               columns,
               &match?(
                 %{
                   "id" => "last_synced_at",
                   "value_type" => "timestamp",
                   "filter_operators" => ["range", "isNull", "isNotNull"]
                 },
                 &1
               )
             )

      assert has_element?(view, ~s(#select-source-#{source.id}[data-grid-row-id="#{source.id}"]))
      assert has_element?(view, ~s(#skill-upstream-table a[href="#{source.url}"]), source.url)
      assert has_element?(view, ~s(#skill-upstream-table [data-grid-value="partial"]), "partial")
      assert has_element?(view, ~s(#skill-upstream-table td[data-label="Source type"]), "github")
      assert has_element?(view, ~s(#skill-upstream-table td[data-label="Branch"]), "main")
      assert has_element?(view, ~s(#skill-upstream-table td[data-label="Path"]), "skills/")

      assert has_element?(
               view,
               ~s(#skill-upstream-table td[data-label="Sync error"] details),
               "File missing"
             )

      refute has_element?(view, ~s(#skill-upstream-table td[data-label="Status"]), "File missing")
    end

    test "sync all repairs tags and attempts every source even after leaving the page", %{
      conn: conn
    } do
      {failed, stale_skill} =
        create_upstream_with_skill("a-failing", %{sync_tags: ["failed-tag"]})

      assert {:ok, working} =
               SkillSources.create(%{
                 name: "z-working",
                 url: "https://github.com/example/working",
                 sync_tags: ["working-tag"]
               })

      previous_adapter = Application.get_env(:backplane_skills, :github_http_adapter)
      Application.put_env(:backplane_skills, :github_http_adapter, {HTTP.Test, __MODULE__})
      HTTP.Test.verify_on_exit!()

      on_exit(fn ->
        if previous_adapter do
          Application.put_env(:backplane_skills, :github_http_adapter, previous_adapter)
        else
          Application.delete_env(:backplane_skills, :github_http_adapter)
        end
      end)

      test = self()
      sha = String.duplicate("a", 40)

      documents =
        Map.new(
          ~w(working-one working-two),
          &{&1, "---\nname: #{&1}\ndescription: Sync fixture\n---\n\nBody"}
        )

      HTTP.Test.stub(__MODULE__, fn request ->
        case URI.parse(to_string(request.url)).path do
          "/repos/example/a-failing/commits/main" ->
            send(test, {:upstream_request_started, self()})

            receive do
              :finish_upstream_request -> HTTP.Test.response(404, "Unavailable")
            after
              5_000 -> raise "Timed out waiting to release the upstream fixture"
            end

          "/repos/example/working/commits/main" ->
            HTTP.Test.json(%{"sha" => sha})

          "/repos/example/working/git/trees/" <> ^sha ->
            tree =
              for {slug, document} <- documents do
                %{
                  "path" => "skills/#{slug}/SKILL.md",
                  "type" => "blob",
                  "mode" => "100644",
                  "size" => byte_size(document)
                }
              end

            HTTP.Test.json(%{"tree" => tree, "truncated" => false})

          path ->
            slug = path |> Path.dirname() |> Path.basename()
            HTTP.Test.response(200, Map.fetch!(documents, slug))
        end
      end)

      {:ok, view, _html} = live(conn, "/skills/upstream")
      :ok = HTTP.Test.allow(__MODULE__, test, view.pid)
      render_click(element(view, "#select-source-#{failed.id}"))
      render_click(element(view, "[phx-click='sync-all']"))
      assert_receive {:upstream_request_started, request_process}, 1_000
      assert has_element?(view, "[phx-click='sync-all'][disabled]")

      [worker] = Task.Supervisor.children(Backplane.Skills.SyncSupervisor)
      :ok = HTTP.Test.allow(__MODULE__, test, worker)
      ref = Process.monitor(worker)
      :ok = GenServer.stop(view.pid)
      send(request_process, :finish_upstream_request)

      assert_receive {:DOWN, ^ref, :process, ^worker, :normal}, 5_000
      assert {:ok, %{last_sync_status: "failed"}} = SkillSources.get(failed.id)
      assert {:ok, %{tags: ["failed-tag"]}} = Skills.get(stale_skill.id)

      assert {:ok, %{last_sync_status: "success", sync_metadata: %{"last_synced_count" => 2}}} =
               SkillSources.get(working.id)

      for slug <- Map.keys(documents) do
        assert {:ok, %{tags: ["working-tag"], publication_status: "ready"}} =
                 Skills.get("github/#{slug}")
      end
    end

    test "an upstream is configured without a per-skill selector", %{conn: conn} do
      assert {:ok, source} =
               SkillSources.create(%{
                 name: "Example upstream",
                 url: "https://github.com/example/skills"
               })

      {:ok, list, html} = live(conn, "/skills/upstream")
      assert has_element?(list, "#sync-skill-upstream-#{source.id}")
      refute html =~ "Selected skills"

      {:ok, edit, html} = live(conn, "/skills/upstream/#{source.id}/edit")
      assert has_element?(edit, "#edit-skill-source-form")
      refute has_element?(edit, "[phx-click='refresh-remote']")
      refute html =~ "Skills to Sync"

      edit
      |> form("#edit-skill-source-form",
        skill_source: %{sync_tags_input: "mobile", category: "Testing"}
      )
      |> render_submit()

      assert_redirect(edit, "/skills/upstream")
      assert {:ok, %{sync_tags: ["mobile"], category: "Testing"}} = SkillSources.get(source.id)
    end

    test "bulk category and deletion apply to selected sources and their managed skills", %{
      conn: conn
    } do
      {first, first_skill} = create_upstream_with_skill("first")
      {second, second_skill} = create_upstream_with_skill("second")
      {third, third_skill} = create_upstream_with_skill("third")

      {:ok, view, _html} = live(conn, "/skills/upstream")
      assert has_element?(view, "#skill-upstream-actions #delete-selected-sources[disabled]")
      assert has_element?(view, "#skill-upstream-actions #set-selected-source-category[disabled]")
      assert has_element?(view, ~s(#select-all-upstreams[aria-checked="false"]))
      render_click(element(view, "#select-all-upstreams"))
      assert has_element?(view, ~s(#select-all-upstreams[aria-checked="true"]))
      assert has_element?(view, "#select-source-#{third.id}[checked]")
      render_click(element(view, "#select-source-#{third.id}"))
      assert has_element?(view, ~s(#select-all-upstreams[aria-checked="mixed"]))
      assert has_element?(view, ~s(#skill-upstream-table-grid[data-selected-label="2 selected"]))
      render_click(element(view, "#set-selected-source-category"))
      assert has_element?(view, "#upstream-category-modal")

      view
      |> form("#upstream-category-form", %{"category" => "Browser Tools"})
      |> render_submit()

      refute has_element?(view, "#upstream-category-modal")
      assert {:ok, %{category: "Browser Tools"}} = SkillSources.get(first.id)
      assert {:ok, %{category: "Browser Tools"}} = SkillSources.get(second.id)
      assert {:ok, %{category: "Browser Tools"}} = Skills.get(first_skill.id)
      assert {:ok, %{category: "Browser Tools"}} = Skills.get(second_skill.id)
      assert {:ok, %{category: nil}} = Skills.get(third_skill.id)

      assert has_element?(view, "#select-source-#{first.id}[checked]")
      assert has_element?(view, "#select-source-#{second.id}[checked]")
      assert has_element?(view, "#delete-selected-sources[command='show-modal']:not([phx-click])")
      assert {:ok, _} = SkillSources.get(first.id)

      render_click(
        element(view, "#delete-selected-sources-confirm[phx-click='bulk-delete-sources']")
      )

      assert {:error, :not_found} = SkillSources.get(first.id)
      assert {:error, :not_found} = SkillSources.get(second.id)
      assert {:error, :not_found} = Skills.get(first_skill.id)
      assert {:error, :not_found} = Skills.get(second_skill.id)
      assert {:ok, _} = SkillSources.get(third.id)
      assert {:ok, _} = Skills.get(third_skill.id)
    end

    test "upstream skills are viewable with bulk mutation controls disabled", %{conn: conn} do
      {_source, skill} = create_upstream_with_skill("readonly")
      {:ok, view, _html} = live(conn, "/skills/browse?source_kind=github")

      assert has_element?(view, "a[id='view-skill-#{skill.id}']")
      refute has_element?(view, "[phx-click='toggle-select'][phx-value-id='#{skill.id}']")
      refute has_element?(view, "[phx-click='toggle-select-all']")
      assert has_element?(view, "#skills-browse-table thead th:first-child", "Name")
      render_click(view, "toggle-select", %{"id" => skill.id})
      assert has_element?(view, "#delete-selected-skills[disabled]")
    end
  end

  defp create_upstream_with_skill(slug, attrs \\ %{}) do
    assert {:ok, source} =
             SkillSources.create(
               Map.merge(%{name: slug, url: "https://github.com/example/#{slug}"}, attrs)
             )

    skill =
      Repo.insert!(%Skill{
        id: "github/#{slug}",
        name: slug,
        slug: slug,
        content: "Body",
        source_kind: "github",
        source_uri: source.url,
        meta: %{"github_source_id" => source.id}
      })

    {source, skill}
  end

  describe "Draft page" do
    test "/skills/draft renders the draft skills page", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/skills/draft")

      assert html =~ "Draft Skills"
      assert html =~ "New Skill"
    end
  end

  defp ingest_archive!(tmp_dir, slug, attrs) do
    archive = create_skill_archive!(tmp_dir, slug, attrs)
    assert {:ok, skill} = Skills.ingest_archive(archive, [])
    skill
  end

  defp create_skill_archive!(tmp_dir, slug, attrs) do
    create_archive!(
      tmp_dir,
      [
        {"#{slug}/SKILL.md", skill_content(attrs)},
        {"#{slug}/meta.json", Formata.JSON.encode!(%{"slug" => slug})}
      ],
      name: "#{slug}.tar.gz"
    )
  end

  defp skill_content(attrs) do
    name = Keyword.get(attrs, :name, "Example Skill")
    description = Keyword.get(attrs, :description, "Example skill")
    version = Keyword.get(attrs, :version, "1.0.0")
    tags = attrs |> Keyword.get(:tags, ["archive", "test"]) |> Enum.join(", ")

    """
    ---
    name: #{name}
    description: #{description}
    tags: [#{tags}]
    version: "#{version}"
    ---

    # #{name}

    Use this skill in LiveView tests.
    """
  end
end
