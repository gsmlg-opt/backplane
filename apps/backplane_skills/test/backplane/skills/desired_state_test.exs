defmodule Backplane.Skills.DesiredStateTest do
  use BackplaneSkills.DataCase, async: false

  alias Backplane.Repo

  alias Backplane.Skills.{
    AgentManage,
    Assignments,
    Blob,
    DesiredState,
    Hosts,
    HostSkillSelection,
    Revision,
    Skill
  }

  setup do
    AgentManage.clear()
    on_exit(fn -> AgentManage.clear() end)
  end

  describe "for_host/1" do
    test "starts with the default directory and reads legacy single-directory settings" do
      {:ok, host} = Hosts.create_agent(%{name: "deployment-default"})

      for {stored, expected} <- [
            {%{}, ["~/.agents/skills"]},
            {%{"directory" => nil}, ["~/.agents/skills"]},
            {%{"directory" => "/srv/host-skills"}, ["/srv/host-skills"]}
          ] do
        previous = %{host | skill_selection: stored}
        assert HostSkillSelection.settings(previous)["directories"] == expected

        assert {:ok, %{skill_directories: ^expected, skill_inventory_limit: 1500}} =
                 DesiredState.for_host(previous)
      end
    end

    test "persists multiple deployment directories and an explicit empty list for this host" do
      {:ok, host} = Hosts.create_agent(%{name: "directory-list"})
      paths = ["/srv/one", "~/skills/two"]

      assert {:ok, host} =
               HostSkillSelection.put(host, %{
                 "mode" => "all",
                 "directories" => paths ++ [" /srv/one "]
               })

      assert {:ok, host} = HostSkillSelection.put(host, %{"mode" => "selected"})
      assert {:ok, %{skill_directories: ^paths}} = DesiredState.for_host(host)

      for invalid <- ["relative", "/srv/../etc", "/", "~", nil, ""] do
        assert {:error, :invalid_directory} =
                 HostSkillSelection.put(host, %{
                   "mode" => "all",
                   "directories" => ["/ok", invalid]
                 })
      end

      reloaded = Repo.reload!(host)
      assert reloaded.skill_selection["directories"] == paths

      assert {:ok, host} =
               HostSkillSelection.put(reloaded, %{"mode" => "all", "directories" => []})

      host = Repo.reload!(host)
      assert HostSkillSelection.settings(host)["directories"] == []

      assert {:ok, %{skill_directories: [], report_skill_inventory: true}} =
               DesiredState.for_host(host)
    end

    test "deploys all published skills by default and applies host-specific group and individual choices" do
      {:ok, host} = Hosts.create_agent(%{name: "grouped-host"})
      {:ok, other} = Hosts.create_agent(%{name: "default-host"})
      android = publish_test_skill!("android", %{tags: ["mobile"]})
      ios = publish_test_skill!("ios", %{category: "Debugging"})
      manual = publish_test_skill!("manual", %{})
      _pending = insert_skill!("pending", "pending", "Pending", archive?: false)
      _legacy = insert_skill!("legacy", "legacy", "Legacy")

      assert {:ok,
              %{
                skills: [
                  %{slug: "android", targets: ["agents"]},
                  %{slug: "ios"},
                  %{slug: "legacy"},
                  %{slug: "manual"}
                ]
              }} =
               DesiredState.for_host(host)

      assert {:ok, configured} =
               HostSkillSelection.put(host, %{
                 "mode" => "selected",
                 "tags" => ["mobile"],
                 "categories" => ["Debugging"],
                 "include" => [manual.id],
                 "exclude" => [android.id]
               })

      later = publish_test_skill!("new-mobile", %{tags: ["mobile"]})

      assert {:ok, %{skills: [%{slug: "ios"}, %{slug: "manual"}, %{slug: "new-mobile"}]}} =
               DesiredState.for_host(configured)

      assert {:ok,
              %{
                skills: [
                  %{slug: "android"},
                  %{slug: "ios"},
                  %{slug: "legacy"},
                  %{slug: "manual"},
                  %{slug: "new-mobile"}
                ]
              }} =
               DesiredState.for_host(other)

      assert {:error, :not_found} = AgentManage.skill_bundle_chunk(host.id, android.id, 0)

      assert {:error, :bundle_changed} =
               AgentManage.skill_bundle_chunk(host.id, ios.id, 0, 8, "old")

      assert {:ok, %{"data" => data}} = AgentManage.skill_bundle_chunk(host.id, later.id, 0, 64)
      assert Base.decode64!(data) == "bundle-new-mobile"
    end

    test "returns enabled assignments with websocket bundle metadata" do
      {:ok, host} = Hosts.create_agent(%{"name" => "t430"})
      skill = insert_skill!("db/repo-review", "repo-review", "Repo Review")

      {:ok, _assignment} = Assignments.assign_skill(host, skill, %{"targets" => ["agents"]})

      assert {:ok, desired} = DesiredState.for_host(host)

      assert %{
               schema_version: 2,
               host: %{id: host_id, name: "t430"},
               skills: [entry],
               mcp_servers: []
             } = desired

      assert host_id == host.id

      assert %{
               id: "db/repo-review",
               slug: "repo-review",
               name: "Repo Review",
               version: "0.1.0",
               checksum: checksum,
               targets: ["agents"],
               enabled: true,
               bundle: %{transport: "websocket", event: "get_skill_bundle"}
             } = entry

      assert checksum == skill.content_hash

      assert Map.keys(entry) |> Enum.sort() ==
               [:bundle, :checksum, :enabled, :id, :name, :slug, :targets, :version]
    end

    test "excludes disabled assignments and disabled skills" do
      {:ok, host} = Hosts.create_agent(%{"name" => "t430"})
      enabled_skill = insert_skill!("db/enabled-skill", "enabled-skill", "Enabled Skill")

      disabled_assignment_skill =
        insert_skill!("db/disabled-assignment", "disabled-assignment", "Disabled Assignment")

      disabled_skill =
        insert_skill!("db/disabled-skill", "disabled-skill", "Disabled Skill", enabled: false)

      {:ok, _enabled_assignment} =
        Assignments.assign_skill(host, enabled_skill, %{"targets" => ["agents"]})

      {:ok, assignment} =
        Assignments.assign_skill(host, disabled_assignment_skill, %{"targets" => ["agents"]})

      {:ok, _disabled_assignment} =
        Assignments.update_assignment(assignment, %{"enabled" => false})

      {:ok, _disabled_skill_assignment} =
        Assignments.assign_skill(host, disabled_skill, %{"targets" => ["agents"]})

      assert {:ok, %{skills: [%{slug: "enabled-skill"}]}} = DesiredState.for_host(host)
    end

    test "excludes enabled assigned skills that are not archive-backed" do
      {:ok, host} = Hosts.create_agent(%{"name" => "t430"})
      archive_skill = insert_skill!("db/archive-skill", "archive-skill", "Archive Skill")

      non_archive_skill =
        insert_skill!("db/plain-skill", "plain-skill", "Plain Skill", archive?: false)

      {:ok, _archive_assignment} =
        Assignments.assign_skill(host, archive_skill, %{"targets" => ["agents"]})

      {:ok, _plain_assignment} =
        Assignments.assign_skill(host, non_archive_skill, %{"targets" => ["agents"]})

      assert {:ok, %{skills: [%{slug: "archive-skill"}]}} = DesiredState.for_host(host)
    end
  end

  defp publish_test_skill!(slug, attrs) do
    bytes = "bundle-" <> slug
    digest = "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    revision = String.replace_prefix(digest, "sha256:", "r-")
    {:ok, blob_ref} = Blob.put(bytes)
    on_exit(fn -> Blob.delete(blob_ref) end)

    skill =
      %Skill{
        id: "github/" <> slug,
        slug: slug,
        name: slug,
        content: "# " <> slug,
        current_revision: revision,
        publication_status: "ready",
        source_kind: "github"
      }
      |> struct!(attrs)
      |> Repo.insert!()

    Repo.insert!(%Revision{
      skill_id: skill.id,
      revision: revision,
      artifact_digest: digest,
      blob_ref: blob_ref,
      manifest: %{},
      published_at: DateTime.utc_now()
    })

    skill
  end

  defp insert_skill!(id, slug, name, attrs \\ []) do
    hash = Keyword.get_lazy(attrs, :hash, fn -> "sha256:" <> String.duplicate("b", 64) end)
    archive_hash = String.replace_prefix(hash, "sha256:", "")
    archive? = Keyword.get(attrs, :archive?, true)

    Repo.insert!(%Skill{
      id: id,
      slug: slug,
      name: name,
      version: Keyword.get(attrs, :version, "0.1.0"),
      content: "# #{name}",
      content_hash: hash,
      archive_ref: if(archive?, do: "sha256/#{archive_hash}.tar.gz"),
      source_kind: if(archive?, do: "archive", else: "database"),
      enabled: Keyword.get(attrs, :enabled, true)
    })
  end
end
