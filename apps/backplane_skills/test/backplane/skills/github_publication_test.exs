defmodule Backplane.Skills.GitHubPublicationTest do
  use BackplaneSkills.DataCase, async: false
  alias Backplane.Repo
  alias Backplane.Skills
  alias Backplane.Skills.{LoadingTags, Publication, Registry, Skill, SkillSources}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    setting = "skills.blob.local_root"
    before = :ets.lookup(:backplane_settings, setting)
    :ets.insert(:backplane_settings, {setting, tmp})
    old_adapter = Application.get_env(:backplane_skills, :github_http_adapter)
    loading_tags = :ets.lookup(:backplane_settings, LoadingTags.key())
    Application.put_env(:backplane_skills, :github_http_adapter, {HTTP.Test, __MODULE__})

    on_exit(fn ->
      :ets.delete(:backplane_settings, setting)
      :ets.insert(:backplane_settings, before)
      :ets.delete(:backplane_settings, LoadingTags.key())
      :ets.insert(:backplane_settings, loading_tags)

      if old_adapter,
        do: Application.put_env(:backplane_skills, :github_http_adapter, old_adapter),
        else: Application.delete_env(:backplane_skills, :github_http_adapter)
    end)

    :ok
  end

  test "pausing prevents writes and invalidates even a resumed in-flight snapshot" do
    {:ok, source} = SkillSources.create(%{name: "pause", url: "example/skills"})
    {:ok, paused} = SkillSources.update(source, %{enabled: false})
    assert {:error, :source_paused} = SkillSources.sync_from_source(source)
    assert {:error, :source_paused} = SkillSources.check_sync_token(paused, nil)
    {:ok, active} = SkillSources.update(paused, %{enabled: true})

    stub_snapshot("paused", "100644", [], fn ->
      {:ok, stopped} = SkillSources.update(active, %{enabled: false})
      {:ok, _} = SkillSources.update(stopped, %{enabled: true})
    end)

    assert {:error, :sync_superseded} = SkillSources.sync_from_source(active)
    assert {:ok, current} = SkillSources.get(active.id)
    assert [%{"status" => "superseded"}] = current.sync_metadata["history"]
    assert {:error, :not_found} = Skills.get("github/root")
  end

  test "source forms cannot claim a lease and unleased GitHub writers are rejected" do
    forged = %{"active_sync_token" => Ecto.UUID.generate(), "lease_until" => 9_999_999_999}

    {:ok, source} =
      SkillSources.create(%{name: "lease", url: "example/skills", sync_metadata: forged})

    assert source.sync_metadata == %{}

    assert {:ok, %{sync_metadata: %{}} = updated} =
             SkillSources.update(source, %{"sync_metadata" => forged})

    assert updated.sync_metadata == %{}
    assert {:error, :sync_superseded} = SkillSources.check_sync_token(source, nil)

    assert {:error, :sync_superseded} =
             SkillSources.check_sync_token(source, forged["active_sync_token"])

    attrs = %{
      source_kind: "github",
      source_uri: source.url,
      meta: %{"github_source_id" => source.id, "github_source_path" => "skills/root/SKILL.md"}
    }

    assert {:error, :sync_superseded} = Publication.publish_github(attrs, nil)

    assert {:error, :sync_superseded} =
             Publication.publish_github(attrs, nil, forged["active_sync_token"])

    assert {:error, :upstream_skill_read_only} = Publication.publish_generated(attrs)

    assert {:error, :upstream_skill_read_only} =
             Publication.publish_generated(%{"source_kind" => "github"})
  end

  test "expiration at revision insertion rolls back the publication and stops the run" do
    {:ok, source} = SkillSources.create(%{name: "late-publish", url: "example/skills"})
    stub_snapshot("initial", "100644")
    assert {:ok, %{synced: 1}} = SkillSources.sync_from_source(source)
    assert {:ok, first} = Skills.get("github/root")

    expire_during(source.id, ~s(INSERT INTO "skill_revisions"))
    stub_snapshot("new", "100644", ["skills/extra"])
    assert {:error, :sync_superseded} = SkillSources.sync_from_source(source)
    assert_received :expired
    assert {:ok, ^first} = Skills.get(first.id)
    assert {:error, :not_found} = Skills.get("github/extra")
    revisions = from r in Backplane.Skills.Revision, where: r.skill_id == ^first.id
    assert Repo.aggregate(revisions, :count, :skill_id) == 1
  end

  test "expiration during pruning rolls back deletion and preserves the last complete run" do
    {:ok, source} = SkillSources.create(%{name: "late-prune", url: "example/skills"})
    stub_snapshot("initial", "100644", ["skills/old"])
    assert {:ok, %{synced: 2}} = SkillSources.sync_from_source(source)
    assert {:ok, previous} = SkillSources.get(source.id)
    assert {:ok, old} = Skills.get("github/old")

    expire_during(source.id, ~s(DELETE FROM "skills"))
    stub_snapshot("new", "100644")
    assert {:error, :sync_superseded} = SkillSources.sync_from_source(source)
    assert_received :expired
    assert {:ok, ^old} = Skills.get(old.id)
    assert {:ok, current} = SkillSources.get(source.id)
    assert current.last_synced_at == previous.last_synced_at
    assert current.sync_metadata["history"] == previous.sync_metadata["history"]
  end

  test "a paused GitHub skill cannot be mutated through local publication paths", %{tmp_dir: tmp} do
    {:ok, source} = SkillSources.create(%{name: "pause", url: "example/skills"})
    stub_snapshot("initial", "100644")
    assert {:ok, %{synced: 1}} = SkillSources.sync_from_source(source)
    assert {:ok, skill} = Skills.get("github/root")
    assert {:ok, _} = SkillSources.update(source, %{enabled: false})
    path = Path.join(tmp, skill.archive_ref)
    assert {:ok, bundle} = Publication.inspect_archive(path, skill.id)

    assert {:error, :source_paused} =
             Publication.publish_github(skill, bundle, Ecto.UUID.generate())

    assert {:error, :upstream_skill_read_only} = Publication.publish_existing(skill, path)

    assert {:error, :upstream_skill_read_only} =
             Publication.commit(skill, bundle, skill.archive_ref)

    assert {:error, :upstream_skill_read_only} = Publication.mark_invalid(skill, :malformed)
    assert {:error, :upstream_skill_read_only} = Publication.publish_database(skill)
    assert {:ok, ^skill} = Skills.get(skill.id)
  end

  test "sync publishes complete commit snapshots as enabled and preserves always-return" do
    {:ok, source} =
      SkillSources.create(%{name: "github-fixture", url: "https://github.com/example/skills"})

    stub_snapshot("one", "100644")
    assert {:ok, %{synced: 1, errors: []}} = SkillSources.sync_from_source(source)
    {:ok, first} = Skills.get("github/root")
    assert first.publication_status == "ready"
    assert {:ok, rev} = Publication.resolve(first.id, first.current_revision)
    assert Enum.any?(rev.manifest["files"], &(&1["path"] == "references/list.md"))
    assert {:ok, %{synced: 1}} = SkillSources.sync_from_source(source)
    assert {:ok, %{current_revision: same}} = Skills.get(first.id)
    assert same == first.current_revision
    {:ok, _} = Skills.set_always_return(%{first.id => true})
    assert {:error, :upstream_skill_read_only} = Skills.update(first, %{enabled: false})
    assert {:ok, _revision} = Publication.resolve(first.id)
    stub_snapshot("two", "100644")
    assert {:ok, %{synced: 1}} = SkillSources.sync_from_source(source)
    assert {:ok, %{enabled: true, always_return: true} = second} = Skills.get(first.id)
    refute second.current_revision == first.current_revision
    stub_snapshot("ref", "120000")
    assert {:ok, %{synced: 0, errors: [_]}} = SkillSources.sync_from_source(source)
    assert {:ok, %{current_revision: retained}} = Skills.get(first.id)
    assert retained == second.current_revision
  end

  test "preview and sync include all skills under the configured path regardless of old selections" do
    {:ok, source} =
      SkillSources.create(%{name: "github-fixture", url: "https://github.com/example/skills"})

    Repo.query!("UPDATE skill_sources SET selected_skills = ARRAY['root'] WHERE id::text = $1", [
      source.id
    ])

    assert {:ok, source} = SkillSources.get(source.id)
    stub_snapshot("one", "100644", ["skills/extra", "other/outside"])

    assert {:ok, [%{slug: "root"}, %{slug: "extra"}]} = SkillSources.preview_sync(source)
    assert {:ok, %{synced: 2, errors: []}} = SkillSources.sync_from_source(source)
    assert {:ok, _revision} = Publication.resolve("github/root")
    assert {:ok, _revision} = Publication.resolve("github/extra")
    assert {:error, :not_found} = Publication.resolve("github/outside")
  end

  test "saving upstream tags immediately updates its existing skills and their directory membership" do
    {:ok, source} =
      SkillSources.create(%{
        name: "github-fixture",
        url: "https://github.com/example/skills",
        sync_tags: ["document", "previous"],
        category: "original-source"
      })

    :ok = LoadingTags.save(["mobile"])
    stub_snapshot("one", "100644")
    assert {:ok, %{synced: 1}} = SkillSources.sync_from_source(source)
    assert {:ok, skill} = Skills.get("github/root")
    assert skill.tags == ["document", "previous"]
    assert skill.category == "original-source"
    assert {:ok, %{data: []}} = Publication.always_entry(skill.id)

    assert {:ok, updated} =
             SkillSources.update(source, %{
               "sync_tags" => ["mobile"],
               "category" => " New category "
             })

    assert updated.sync_tags == ["mobile"]
    assert {:ok, retagged} = Skills.get(skill.id)
    assert retagged.tags == ["document", "mobile"]
    assert retagged.category == "New category"
    assert retagged.current_revision == skill.current_revision
    assert retagged.publication_status == "ready"
    assert {:ok, %{tags: ["document", "mobile"]}} = Registry.fetch(skill.id)
    assert {:ok, %{data: [%{skill_id: id}]}} = Publication.always_entry(skill.id)
    assert id == skill.id
    assert %{data: [%{skill_id: ^id}]} = Publication.catalog(tag: "mobile")
    assert %{data: []} = Publication.catalog(tag: "previous")

    assert {:ok, %{synced: 1}} = SkillSources.sync_from_source(source)
    assert {:ok, %{tags: ["document", "mobile"], category: "New category"}} = Skills.get(id)

    assert {:ok, %{category: nil}} = SkillSources.update(updated, %{sync_tags: [], category: ""})
    assert {:ok, %{tags: ["document"], category: "authored"}} = Skills.get(id)
    assert {:ok, %{data: []}} = Publication.always_entry(id)
  end

  test "complete trees remove missing owned skills and retain present skills with failed bundles" do
    {:ok, source} =
      SkillSources.create(%{name: "github-fixture", url: "https://github.com/example/skills"})

    stub_snapshot("one", "100644", ["skills/old"])
    assert {:ok, %{synced: 2, errors: []}} = SkillSources.sync_from_source(source)
    assert {:ok, root} = Skills.get("github/root")
    assert {:ok, _} = Publication.resolve("github/old")

    HTTP.Test.stub(__MODULE__, fn request ->
      case URI.parse(to_string(request.url)).path do
        "/repos/example/skills/commits/main" ->
          HTTP.Test.json(%{"sha" => String.duplicate("a", 40)})

        _ ->
          HTTP.Test.json(%{"tree" => [], "truncated" => true})
      end
    end)

    assert {:error, :incomplete_tree} = SkillSources.sync_from_source(source)
    assert {:ok, _} = Publication.resolve("github/old")

    stub_snapshot("partial", "120000")
    assert {:ok, %{errors: [_]}} = SkillSources.sync_from_source(source)
    assert {:error, :not_found} = Publication.resolve("github/old")
    assert {:ok, _} = Publication.resolve(root.id, root.current_revision)

    stub_snapshot("two", "100644", ["skills/new"])
    assert {:ok, %{synced: 2, errors: []}} = SkillSources.sync_from_source(source)
    assert {:error, :not_found} = Skills.get("github/old")
    assert {:error, :not_found} = Publication.resolve("github/old")
    assert {:ok, _} = Publication.resolve("github/new")
    assert {:ok, _} = Publication.resolve(root.id, root.current_revision)

    assert {:ok, %{last_sync_status: "success", last_synced_at: %DateTime{}}} =
             SkillSources.get(source.id)

    assert {:ok, _} = SkillSources.delete(source)
    assert {:error, :not_found} = Skills.get("github/root")
    assert {:error, :not_found} = Skills.get("github/new")
  end

  test "same-named paths keep stable identities and are removed only from their owning source" do
    assert {:ok, first} =
             SkillSources.create(%{
               name: "first",
               url: "https://github.com/example/skills",
               sync_tags: ["first"]
             })

    assert {:ok, second} =
             SkillSources.create(%{
               name: "second",
               url: "https://github.com/example/other",
               sync_tags: ["second"]
             })

    stub_snapshot("initial", "100644")
    assert {:ok, %{published: [%{id: "github/root"}]}} = SkillSources.sync_from_source(first)

    stub_snapshot("overlap", "100644", ["skills/team/root"])

    assert {:ok, %{published: [_, %{id: nested_id}], errors: []}} =
             SkillSources.sync_from_source(first)

    assert nested_id != "github/root"

    assert {:ok, %{meta: %{"github_source_path" => "skills/team/root/SKILL.md"}, tags: ["first"]}} =
             Skills.get(nested_id)

    stub_snapshot("other", "100644", [], fn -> :ok end, "other")

    assert {:ok, %{published: [%{id: second_id}], errors: []}} =
             SkillSources.sync_from_source(second)

    refute second_id in ["github/root", nested_id]
    assert {:ok, %{published: [%{id: ^second_id}]}} = SkillSources.sync_from_source(second)

    stub_snapshot("removed", "100644")
    assert {:ok, %{published: [%{id: "github/root"}]}} = SkillSources.sync_from_source(first)
    assert {:error, :not_found} = Skills.get(nested_id)

    assert {:ok, %{meta: %{"github_source_id" => second_owner}, tags: ["document", "second"]}} =
             Skills.get(second_id)

    assert second_owner == second.id
  end

  test "upstream skills reject direct and bulk mutations" do
    {:ok, source} =
      SkillSources.create(%{name: "github-fixture", url: "https://github.com/example/skills"})

    stub_snapshot("one", "100644")
    assert {:ok, %{synced: 1}} = SkillSources.sync_from_source(source)
    assert {:ok, skill} = Skills.get("github/root")

    assert {:error, :upstream_skill_read_only} = Skills.update(skill, %{tags: ["local"]})

    assert {:error, :upstream_skill_read_only} =
             Backplane.Skills.Sources.Database.update(skill.id, %{category: "local"})

    assert {:error, :upstream_skill_read_only} = Skills.delete(skill)
    assert [] = Skills.delete_many([skill.id])
    assert {0, nil} = Skills.bulk_update_tags([skill.id], ["local"])
    assert {0, nil} = Skills.bulk_update_category([skill.id], "local")
    assert {0, nil} = Skills.rename_category("authored", "local")
    assert {0, nil} = Skills.delete_category("authored")
    assert :ok = Skills.rename_tag("document", "local")
    assert :ok = Skills.delete_tag("document")
    assert {:ok, ^skill} = Skills.get(skill.id)
  end

  test "an in-flight sync cannot publish or prune after the source path changes" do
    assert {:ok, source} =
             SkillSources.create(%{
               name: "github-fixture",
               url: "https://github.com/example/skills"
             })

    stub_snapshot("one", "100644", ["skills/old"])
    assert {:ok, %{synced: 2}} = SkillSources.sync_from_source(source)
    assert {:ok, root} = Skills.get("github/root")

    stub_snapshot("superseded", "100644", ["skills/stale"], fn ->
      assert {:ok, _} = SkillSources.update(source, %{path_prefix: "other/"})
    end)

    assert {:error, :sync_superseded} = SkillSources.sync_from_source(source)
    assert {:ok, ^root} = Skills.get(root.id)
    assert {:ok, _} = Skills.get("github/old")
    assert {:error, :not_found} = Skills.get("github/stale")
  end

  test "legacy published skills keep their own tags and other upstreams are unaffected" do
    attrs = %{
      url: "https://github.com/example/skills",
      sync_tags: ["document", "previous"]
    }

    {:ok, source} = SkillSources.create(Map.put(attrs, :name, "main"))
    {:ok, other} = SkillSources.create(Map.merge(attrs, %{name: "other", branch: "other"}))
    stub_snapshot("one", "100644")
    assert {:ok, %{synced: 1}} = SkillSources.sync_from_source(source)
    assert {:ok, skill} = Skills.get("github/root")

    skill
    |> Ecto.Changeset.change(
      meta: Map.delete(skill.meta, "github_inherited_tags"),
      tags: skill.tags ++ ["local"]
    )
    |> Repo.update!()

    unrelated =
      Repo.insert!(%Skill{
        id: "github/unrelated",
        slug: "unrelated",
        name: "unrelated",
        content: "Body",
        tags: ["previous"],
        source_kind: "github",
        source_uri: source.url,
        meta: %{"github_source_id" => other.id}
      })

    assert {:ok, _} = SkillSources.update(source, %{sync_tags: ["mobile"]})
    assert {:ok, %{tags: ["document", "local", "mobile"]}} = Skills.get(skill.id)
    assert {:ok, %{tags: ["previous"]}} = Skills.get(unrelated.id)
  end

  # Ecto reports queries synchronously. Move the deadline inside this sandbox
  # transaction exactly after the protected statement, without timer races.
  defp expire_during(source_id, prefix) do
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:backplane, :repo, :query],
        &__MODULE__.expire_lease/4,
        {self(), source_id, prefix}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def expire_lease(_, _, %{query: query}, {owner, source_id, prefix}) do
    if self() == owner and String.starts_with?(query, prefix) do
      %{num_rows: 1} =
        Repo.query!(
          "UPDATE skill_sources SET sync_metadata = jsonb_set(sync_metadata, '{lease_until}', '0') WHERE id::text = $1",
          [source_id],
          telemetry_event: nil
        )

      send(owner, :expired)
    end
  end

  defp stub_snapshot(
         reference,
         mode,
         extra_dirs \\ [],
         before_tree \\ fn -> :ok end,
         repo \\ "skills"
       ) do
    sha = :crypto.hash(:sha, reference) |> Base.encode16(case: :lower)

    doc =
      "---\nname: root\ndescription: Example work\ntags: [document]\ncategory: authored\n---\n\nquartzneedle"

    extra_documents =
      Enum.map(extra_dirs, fn dir ->
        name = Path.basename(dir)

        {dir <> "/SKILL.md", "---\nname: #{name}\ndescription: Example work\n---\n\nBody",
         "100644"}
      end)

    files = [
      {"skills/root/SKILL.md", doc, "100644"},
      {"skills/root/references/list.md", reference, mode} | extra_documents
    ]

    tree =
      Enum.map(files, fn {path, bytes, file_mode} ->
        %{"path" => path, "type" => "blob", "mode" => file_mode, "size" => byte_size(bytes)}
      end)

    documents =
      Map.new(files, fn {path, bytes, _mode} -> {"/example/#{repo}/#{sha}/#{path}", bytes} end)

    commits_path = "/repos/example/#{repo}/commits/main"
    tree_path = "/repos/example/#{repo}/git/trees/#{sha}"

    HTTP.Test.stub(__MODULE__, fn request ->
      case URI.parse(to_string(request.url)).path do
        ^commits_path ->
          HTTP.Test.json(%{"sha" => sha})

        ^tree_path ->
          before_tree.()
          HTTP.Test.json(%{"tree" => tree, "truncated" => false})

        path ->
          HTTP.Test.response(200, Map.fetch!(documents, path))
      end
    end)
  end
end
