defmodule Backplane.Admin.SourceHistoryLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Plugins
  alias Backplane.Skills.SkillSources

  test "a shared list uses typed source keys, scope defaults and bounded run details", %{
    conn: conn
  } do
    {:ok, skill} = SkillSources.create(%{name: "Same", url: "example/skills"})

    {:ok, plugin} =
      Plugins.create_source(%{
        name: "Same",
        url: "https://example.org/p",
        credential_name: "private-reference",
        sync_paused: true,
        last_attempt_at: DateTime.utc_now()
      })

    {:ok, view, _} = live(conn, "/skills/upstream/history")
    assert has_element?(view, "#history-skill-#{skill.id}")
    refute has_element?(view, "#history-plugin-#{plugin.id}")
    view |> element("#source-filter-all") |> render_click()
    assert has_element?(view, "#history-skill-#{skill.id}")
    assert has_element?(view, "#history-plugin-#{plugin.id}")
    refute render(view) =~ "private-reference"
    view |> element("#history-plugin-#{plugin.id}") |> render_click()
    assert has_element?(view, "#source-runs", "No recorded sync attempts.")
    {:ok, plugins, _} = live(conn, "/plugins/upstreams/history")
    refute has_element?(plugins, "#history-skill-#{skill.id}")
    assert has_element?(plugins, "#history-grid", "Paused")
    {:ok, upstreams, _} = live(conn, "/plugins/upstreams?source_id=#{plugin.id}")
    assert has_element?(upstreams, "#pause-source-#{plugin.id}", "Resume sync")
  end

  for mode <- [:delete, :revoke] do
    @mode mode
    test "source preview requires an explicit choice for #{mode}", %{conn: conn} do
      {:ok, source} = Plugins.create_source(%{name: "source", url: "https://example.org/project"})

      files = %{
        "plugin.json" =>
          Formata.JSON.encode!(%{
            "$schema" => Backplane.PluginProtocol.Manifest.schema(),
            "name" => "review"
          })
      }

      {:ok, release} = Plugins.import_files(files, %{publisher: "upstream", source_id: source.id})
      {:ok, _} = Plugins.publish_release(release.id)
      target = "client:" <> Ecto.UUID.generate()
      {:ok, installation} = Plugins.set_desired(target, release.plugin_id, release.id)
      {:ok, view, _} = live(conn, "/plugins/upstreams")
      view |> element("#delete-source-#{source.id}") |> render_click()
      assert has_element?(view, "#confirm-impact", "Delete only")
      assert has_element?(view, "#confirm-and-revoke", "Delete and revoke")
      assert Plugins.get_source(source.id)

      button = if @mode == :revoke, do: "#confirm-and-revoke", else: "#confirm-impact"
      view |> element(button) |> render_click()
      refute Plugins.get_source(source.id)
      ids = Enum.map(Plugins.Installations.pending(target), & &1.id)
      assert ids == if(@mode == :revoke, do: [installation.id], else: [])
    end
  end

  test "paused GitHub sources stay editable and generic Git is legacy only", %{conn: conn} do
    {:ok, skill} = SkillSources.create(%{name: "One", url: "org/one"})

    {:ok, legacy} =
      SkillSources.create(%{name: "Other", url: "https://example.org/old", source_type: "git"})

    {:ok, view, _} = live(conn, "/skills/upstream")
    view |> element("#pause-skill-upstream-#{skill.id}") |> render_click()
    assert {:ok, %{enabled: false}} = SkillSources.get(skill.id)
    assert has_element?(view, "#sync-skill-upstream-#{skill.id}[disabled]")
    assert has_element?(view, "#sync-skill-upstream-#{legacy.id}[disabled]")
    assert has_element?(view, "#edit-skill-upstream-#{legacy.id}")
    view |> element("#pause-skill-upstream-#{skill.id}") |> render_click()
    assert {:ok, %{enabled: true}} = SkillSources.get(skill.id)
    {:ok, create, _} = live(conn, "/skills/upstream/new")
    refute has_element?(create, "option[value=git]")
  end
end
