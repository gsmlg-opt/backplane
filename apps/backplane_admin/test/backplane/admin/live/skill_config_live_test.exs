defmodule Backplane.Admin.SkillConfigLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.{Repo, Settings}
  alias Backplane.Settings.Setting
  alias Backplane.Skills.{LoadingTags, SearchCategories, Skill}

  setup do
    for {key, value} <- [{SearchCategories.key(), []}, {LoadingTags.key(), nil}] do
      previous = :ets.lookup(:backplane_settings, key)
      :ok = Settings.set(key, value)

      on_exit(fn ->
        :ets.delete(:backplane_settings, key)
        :ets.insert(:backplane_settings, previous)
      end)
    end

    :ok
  end

  test "loading tags determine the mode for tagged skills and preserve individual selections", %{
    conn: conn
  } do
    skill =
      Repo.insert!(%Skill{
        id: "tagged",
        slug: "tagged",
        name: "Tagged",
        content: "Body",
        tags: ["mobile"]
      })

    {:ok, view, _html} = live(conn, "/skills/config")
    assert has_element?(view, "#skill-config-settings.settings-list .settings-section")
    assert has_element?(view, "#skill-config-settings .settings-row #edit-skill-loading-tags")
    refute has_element?(view, "#skill-loading-tags-form")
    view |> element("#edit-skill-loading-tags") |> render_click()
    assert has_element?(view, "#skill-loading-tags-form input[name='tags[]'][value=mobile]")
    view |> element("#skill-loading-tags-modal button[phx-click=cancel]") |> render_click()
    assert LoadingTags.get() == nil
    refute has_element?(view, "#skill-loading-tags-modal")

    view |> element("#edit-skill-loading-tags") |> render_click()
    view |> form("#skill-loading-tags-form", tags: ["mobile"]) |> render_submit()

    assert LoadingTags.get() == ["mobile"]
    assert has_element?(view, "#skill-loading-tag-summary", "Loading tags: mobile")
    refute has_element?(view, ~s(input[phx-value-id="#{skill.id}"]))
    refute has_element?(view, "#skill-config-select-page")
    assert has_element?(view, "#set-selected-skill-always-return[disabled]")
    assert has_element?(view, "#set-selected-skill-search-only[disabled]")
    assert has_element?(view, "#save-skill-config[disabled]")
    assert has_element?(view, ~s(td[data-label="Always return"] .badge), "Always return")
    refute Repo.get!(Skill, skill.id).always_return
    refute has_element?(view, "#skill-loading-tags-modal")

    view |> element("#edit-skill-loading-tags") |> render_click()
    assert has_element?(view, "#skill-loading-tags-form input[value=mobile][checked]")

    view
    |> element("#skill-loading-tags-modal button[phx-click=use_individual_loading]")
    |> render_click()

    assert LoadingTags.get() == nil
    assert has_element?(view, ~s(input[phx-value-id="#{skill.id}"]))
  end

  test "labels the multiline category setting and restores it when reopened", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/skills/config")
    assert has_element?(view, "button#edit-skill-search-categories[aria-haspopup=dialog]")
    refute has_element?(view, "#skill-search-categories-form")

    view |> element("#edit-skill-search-categories") |> render_click()

    assert has_element?(
             view,
             "dialog#skill-search-categories-modal #skill-search-categories-form"
           )

    assert has_element?(view, "label[for=skill-search-categories]", "Search categories")

    assert has_element?(
             view,
             "textarea#skill-search-categories[aria-describedby=skill-search-categories-helper]"
           )

    view
    |> form("#skill-search-categories-form", categories: "  Android debugging\niOS debugging\n")
    |> render_submit()

    assert SearchCategories.list() == ["Android debugging", "iOS debugging"]

    assert Repo.get!(Setting, SearchCategories.key()).value == %{
             "v" => ["Android debugging", "iOS debugging"]
           }

    assert render(view) =~ "Search categories saved."
    refute has_element?(view, "#skill-search-categories-modal")

    view |> element("#edit-skill-search-categories") |> render_click()

    assert view
           |> render()
           |> Floki.parse_document!()
           |> Floki.find("#skill-search-categories")
           |> Floki.text() == "Android debugging\niOS debugging"

    assert [
             %{
               action: "skill.search_categories_updated",
               target_type: "system_setting",
               target_id: "skills.search_categories"
             }
           ] =
             Backplane.Admin.Audit.list(%{action: "skill.search_categories_updated"})
  end

  test "skill identity and model invocation policy have separate columns", %{conn: conn} do
    Repo.insert!(%Skill{
      id: "skill/manual-config",
      slug: "manual-config",
      name: "Manual Config",
      meta: %{"disable-model-invocation" => true},
      content: "---\nname: manual-config\ndisable-model-invocation: true\n---\n\nBody"
    })

    {:ok, view, _} = live(conn, "/skills/config")
    assert has_element?(view, ~s(td[data-label="Skill"]), "Manual Config")
    refute has_element?(view, ~s(td[data-label="Skill"] [title="disable-model-invocation: true"]))

    assert has_element?(
             view,
             ~s(td[data-label="Model invocation"] [title="disable-model-invocation: true"]),
             "Manual only"
           )
  end

  test "validation preserves input and staged Always return selections", %{conn: conn} do
    skill =
      Repo.insert!(%Skill{
        id: "search-category-view",
        slug: "search-category-view",
        name: "Category View",
        content: "Body"
      })

    {:ok, view, _html} = live(conn, "/skills/config")
    view |> element(~s(input[phx-value-id="#{skill.id}"])) |> render_click()

    view
    |> element("button[phx-click=set-selected-loading][phx-value-always=true]")
    |> render_click()

    view |> element("#edit-skill-search-categories") |> render_click()
    too_long = String.duplicate("x", 513)

    view |> form("#skill-search-categories-form", categories: too_long) |> render_submit()

    assert has_element?(
             view,
             "#skill-search-categories[aria-invalid=true][aria-describedby=skill-search-categories-errors]",
             too_long
           )

    assert render(view) =~ "Each category must fit within 512 UTF-8 bytes."
    assert has_element?(view, ~s(td[data-label="Always return"] .badge), "Always return")
    assert SearchCategories.list() == []
    assert Repo.get!(Skill, skill.id).always_return == false

    view |> element("#cancel-skill-search-categories") |> render_click()
    refute has_element?(view, "#skill-search-categories-modal")
    assert SearchCategories.list() == []

    view |> element("#edit-skill-search-categories") |> render_click()
    refute has_element?(view, "#skill-search-categories-errors")
    refute has_element?(view, "#skill-search-categories", too_long)

    view
    |> form("#skill-search-categories-form", categories: "Android debugging")
    |> render_submit()

    assert SearchCategories.list() == ["Android debugging"]
    assert has_element?(view, ~s(td[data-label="Always return"] .badge), "Always return")
    assert Repo.get!(Skill, skill.id).enabled
    assert Repo.get!(Skill, skill.id).always_return == false

    view |> element("#edit-skill-search-categories") |> render_click()
    view |> form("#skill-search-categories-form", categories: "") |> render_submit()
    assert SearchCategories.list() == []
  end

  test "uses server_page filtering across pages without local column filters", %{conn: conn} do
    now = DateTime.utc_now()

    entries =
      for index <- 1..25 do
        slug = "cfg-" <> String.pad_leading(Integer.to_string(index), 2, "0")

        %{
          id: "skill/#{slug}",
          slug: slug,
          name: slug,
          content: "Body",
          enabled: index != 24,
          publication_status: if(index == 25, do: "ready", else: "pending"),
          inserted_at: now,
          updated_at: now
        }
      end

    Repo.insert_all(Skill, entries)

    {:ok, view, _html} = live(conn, "/skills/config")
    assert_server_page_grid!(view, "#skill-config-table-grid", "q", ["status"])

    assert has_element?(view, "#skill-config-pagination-range", "1–20/25")
    refute has_element?(view, "#skill-config-table tbody", "cfg-25")

    render_hook(view, "filter", %{"q" => "", "status" => ["disabled", "ready"]})
    assert has_element?(view, "#skill-config-pagination-range", "1–2/2")
    assert has_element?(view, "#skill-config-table tbody tr", ~r/cfg-24.*Disabled/s)
    assert has_element?(view, "#skill-config-table tbody tr", ~r/cfg-25.*ready/s)
    refute has_element?(view, "#skill-config-table tbody", "cfg-01")

    render_hook(view, "filter", %{"q" => "cfg-25"})
    assert has_element?(view, "#skill-config-pagination-range", "1–1/1")
    assert has_element?(view, "#skill-config-table tbody", "cfg-25")
    refute has_element?(view, "#skill-config-table tbody", "cfg-01")

    view |> element("#skill-config-select-page") |> render_click()
    assert has_element?(view, "#skill-config-pagination-selected", "1 selected")
    view |> element("#set-selected-skill-always-return") |> render_click()
    view |> element("#save-skill-config") |> render_click()

    assert {:ok, %{always_return: true}} = Backplane.Skills.get("skill/cfg-25")

    for index <- 1..24 do
      slug = "cfg-" <> String.pad_leading(Integer.to_string(index), 2, "0")
      assert {:ok, %{always_return: false}} = Backplane.Skills.get("skill/#{slug}")
    end
  end
end
