defmodule Backplane.Skills.SyncStatusesTest do
  use BackplaneSkills.DataCase, async: false

  alias Backplane.Skills.{AgentManage, HostStatus, Hosts, SyncStatuses}

  import BackplaneSkills.Fixtures, only: [insert_skill: 1]

  setup do
    AgentManage.clear()
    on_exit(fn -> AgentManage.clear() end)
  end

  describe "record_sync_result/2" do
    test "keeps same-name skills separate and follows their IDs across renames" do
      {:ok, host} = Hosts.create_agent(%{name: "same-name-skills"})
      a = insert_skill(id: "first", slug: "first", name: "Shared name")
      b = insert_skill(id: "second", slug: "second", name: "Shared name")
      rows = Enum.map([a, b], &result/1)

      assert {:ok, [first, second]} = SyncStatuses.record_sync_result(host, %{"results" => rows})
      assert first.id != second.id
      assert first.skill_id == a.id
      assert second.skill_id == b.id
      assert Repo.aggregate(HostStatus, :count) == 2

      renamed = Map.put(result(a), "skill_name", "Renamed")
      assert {:ok, [updated]} = SyncStatuses.record_sync_result(host, %{"results" => [renamed]})
      assert updated.id == first.id
      assert updated.skill_name == "Renamed"
      assert Repo.aggregate(HostStatus, :count) == 2
    end

    test "uses slug identities for reports without IDs and preserves legacy name reports" do
      {:ok, host} = Hosts.create_agent(%{name: "slug-and-name-identities"})

      rows = [
        %{"skill_slug" => "one", "skill_name" => "Same", "status" => "installed"},
        %{"skill_slug" => "two", "skill_name" => "Same", "status" => "failed"},
        %{"skill_name" => "Same", "status" => "removed"}
      ]

      assert {:ok, first} = SyncStatuses.record_sync_result(host, %{"results" => rows})
      assert {:ok, repeated} = SyncStatuses.record_sync_result(host, %{"results" => rows})
      assert Enum.map(first, & &1.id) == Enum.map(repeated, & &1.id)
      assert Repo.aggregate(HostStatus, :count) == 3
      assert Enum.map(repeated, & &1.status) == ["installed", "failed", "removed"]
    end

    test "a manifest removal with only a slug updates the previously installed skill" do
      {:ok, host} = Hosts.create_agent(%{name: "manifest-removal"})
      skill = insert_skill(id: "removed", slug: "removed", name: "Removed")

      assert {:ok, [first]} =
               SyncStatuses.record_sync_result(host, %{"results" => [result(skill)]})

      Repo.delete!(skill)

      removed = %{"skill_name" => "Removed", "skill_slug" => "removed", "status" => "removed"}
      assert {:ok, [updated]} = SyncStatuses.record_sync_result(host, %{"results" => [removed]})
      assert updated.id == first.id
      assert updated.status == "removed"
      assert updated.skill_id == nil
      assert Repo.aggregate(HostStatus, :count) == 1
    end

    test "deleting a skill retains its identity without colliding with another skill" do
      {:ok, host} = Hosts.create_agent(%{name: "deleted-skill-identity"})
      a = insert_skill(id: "original", slug: "original", name: "Shared name")
      assert {:ok, [first]} = SyncStatuses.record_sync_result(host, %{"results" => [result(a)]})
      Repo.delete!(a)
      retained = Repo.reload!(first)
      assert retained.skill_id == nil
      assert retained.skill_key == "id:" <> a.id

      assert get_field(HostStatus.changeset(retained, %{status: "removed"}), :skill_key) ==
               retained.skill_key

      b = insert_skill(id: "replacement", slug: "replacement", name: "Shared name")
      assert {:ok, [second]} = SyncStatuses.record_sync_result(host, %{"results" => [result(b)]})
      assert first.id != second.id
      assert Repo.aggregate(HostStatus, :count) == 2
      assert Repo.reload!(retained).skill_slug == "original"
    end

    test "renamed history does not hide the current status from a slug-only removal" do
      {:ok, host} = Hosts.create_agent(%{name: "renamed-removal"})
      skill = insert_skill(id: "renamed", slug: "renamed", name: "Old")
      assert {:ok, [old]} = SyncStatuses.record_sync_result(host, %{"results" => [result(skill)]})
      old |> Ecto.Changeset.change(skill_key: "historical:" <> old.id) |> Repo.update!()

      renamed = Map.put(result(skill), "skill_name", "New")
      assert {:ok, [current]} = SyncStatuses.record_sync_result(host, %{"results" => [renamed]})
      removed = renamed |> Map.delete("skill_id") |> Map.put("status", "removed")
      assert {:ok, [updated]} = SyncStatuses.record_sync_result(host, %{"results" => [removed]})
      assert updated.id == current.id
      assert updated.status == "removed"
      assert Repo.reload!(old).status == "installed"
      assert Repo.aggregate(HostStatus, :count) == 2
    end

    test "batches across the write limit and keeps the last result for a repeated key" do
      {:ok, host} = Hosts.create_agent(%{name: "large-batch"})
      rows = for i <- 1..1001, do: %{"skill_name" => "skill-#{i}", "status" => "noop"}
      last = Map.put(hd(rows), "status", "repaired")
      assert {:ok, saved} = SyncStatuses.record_sync_result(host, %{"results" => rows ++ [last]})
      assert length(saved) == 1002
      assert hd(saved).id == List.last(saved).id
      assert Repo.reload!(hd(saved)).status == "repaired"
      assert Repo.aggregate(HostStatus, :count) == 1001
    end

    test "returns results in input order and persists the last repeated report" do
      {:ok, host} = Hosts.create_agent(%{name: "repeated-status-batch"})

      rows = [
        %{"skill_name" => "one", "status" => "installed"},
        %{"skill_name" => "two", "status" => "noop"},
        %{"skill_name" => "one", "status" => "failed"}
      ]

      assert {:ok, [first, second, last]} =
               SyncStatuses.record_sync_result(host, %{"results" => rows})

      assert first.id == last.id
      assert first.status == "installed"
      assert second.status == "noop"
      assert last.status == "failed"
      assert Repo.reload!(last).status == "failed"
      assert Repo.aggregate(HostStatus, :count) == 2
    end

    test "validates referenced skills before writing any part of the batch" do
      {:ok, host} = Hosts.create_agent(%{name: "missing-skill-status"})

      assert {:error, changeset} =
               SyncStatuses.record_sync_result(host, %{
                 "results" => [
                   %{"skill_name" => "valid", "status" => "installed"},
                   %{"skill_id" => "missing", "skill_name" => "invalid", "status" => "failed"}
                 ]
               })

      assert {"does not exist", _} = changeset.errors[:skill_id]
      assert Repo.all(HostStatus) == []
    end

    test "returns a changeset for a host removed before the report" do
      {:ok, host} = Hosts.create_agent(%{name: "removed-host-status"})
      {:ok, _} = Hosts.delete_agent(host)

      assert {:error, changeset} =
               SyncStatuses.record_sync_result(host, %{
                 "results" => [%{"skill_name" => "one", "status" => "installed"}]
               })

      assert {"does not exist", _} = changeset.errors[:host_id]
      assert Repo.all(HostStatus) == []
    end

    test "writes only changed rows in one batch and leaves identical reports untouched" do
      {:ok, host} = Hosts.create_agent(%{name: "bulk-status-report"})
      rows = for i <- 1..100, do: %{"skill_name" => "skill-#{i}", "status" => "noop"}
      handler = "status-query-#{System.unique_integer([:positive])}"
      owner = self()

      :ok =
        :telemetry.attach(
          handler,
          [:backplane, :repo, :query],
          fn _, _, metadata, _ ->
            if metadata.source == "skill_host_statuses",
              do: send(owner, {:status_query, metadata.query})
          end,
          nil
        )

      try do
        assert {:ok, first} = SyncStatuses.record_sync_result(host, %{"results" => rows})
        assert_receive {:status_query, "SELECT" <> _}
        assert_receive {:status_query, "INSERT INTO" <> _}
        refute_receive {:status_query, _}
        Process.sleep(2)
        assert {:ok, repeated} = SyncStatuses.record_sync_result(host, %{"results" => rows})
        assert_receive {:status_query, "SELECT" <> _}
        refute_receive {:status_query, _}
        assert repeated == first

        [original | rest] = first
        changed = [Map.put(hd(rows), "status", "repaired") | tl(rows)]

        assert {:ok, [updated | ^rest]} =
                 SyncStatuses.record_sync_result(host, %{"results" => changed})

        assert_receive {:status_query, "SELECT" <> _}
        assert_receive {:status_query, "INSERT INTO" <> _}
        refute_receive {:status_query, _}
        assert updated.id == original.id
        assert updated.status == "repaired"
        assert DateTime.compare(updated.updated_at, original.updated_at) == :gt
      after
        :telemetry.detach(handler)
      end
    end

    test "persists a valid sync result for a host" do
      assert {:ok, host} = Hosts.create_agent(%{"name" => "sync-status-host"})

      assert {:ok, [%HostStatus{} = status]} =
               SyncStatuses.record_sync_result(host, %{
                 "results" => [
                   %{
                     "skill_name" => "agent-tools",
                     "skill_slug" => "agent-tools",
                     "checksum" => "sha256:abc",
                     "targets" => ["agents"],
                     "status" => "installed"
                   }
                 ]
               })

      assert status.host_id == host.id
      assert status.skill_name == "agent-tools"
      assert status.status == "installed"
      assert status.skill_slug == "agent-tools"
      assert status.desired_checksum == "sha256:abc"
      assert status.installed_checksum == "sha256:abc"
      assert status.targets == ["agents"]

      persisted = Repo.get_by!(HostStatus, host_id: host.id, skill_name: "agent-tools")
      assert persisted.id == status.id
    end

    test "upserts by host and skill name" do
      assert {:ok, host} = Hosts.create_agent(%{"name" => "sync-status-upsert-host"})

      assert {:ok, [%HostStatus{} = first]} =
               SyncStatuses.record_sync_result(host, %{
                 "results" => [
                   %{
                     "skill_name" => "agent-tools",
                     "checksum" => "sha256:abc",
                     "status" => "installed"
                   }
                 ]
               })

      Process.sleep(2)

      assert {:ok, [%HostStatus{} = updated]} =
               SyncStatuses.record_sync_result(host, %{
                 "results" => [
                   %{
                     "skill_name" => "agent-tools",
                     "checksum" => "sha256:def",
                     "status" => "failed",
                     "error" => "checksum mismatch"
                   }
                 ]
               })

      assert updated.status == "failed"
      assert updated.desired_checksum == "sha256:def"
      assert updated.installed_checksum == "sha256:def"
      assert updated.error == "checksum mismatch"
      assert DateTime.compare(updated.updated_at, first.updated_at) == :gt

      assert [persisted] = Repo.all(HostStatus)
      assert persisted.id == updated.id
      assert persisted.host_id == host.id
      assert persisted.skill_name == "agent-tools"
    end

    test "defaults explicit nil targets and metadata" do
      assert {:ok, host} = Hosts.create_agent(%{"name" => "sync-status-nil-default-host"})

      assert {:ok, [%HostStatus{} = status]} =
               SyncStatuses.record_sync_result(host, %{
                 "results" => [
                   %{
                     "skill_name" => "agent-tools",
                     "targets" => nil,
                     "metadata" => nil,
                     "status" => "installed"
                   }
                 ]
               })

      assert status.targets == []
      assert status.metadata == %{}
    end

    test "rolls back all statuses when a later result is invalid" do
      assert {:ok, host} = Hosts.create_agent(%{"name" => "sync-status-rollback-host"})

      assert {:error, %Ecto.Changeset{}} =
               SyncStatuses.record_sync_result(host, %{
                 "results" => [
                   %{"skill_name" => "valid-skill", "status" => "installed"},
                   %{
                     "skill_name" => "invalid-skill",
                     "targets" => "not-a-list",
                     "status" => "failed"
                   }
                 ]
               })

      assert [] = Repo.all(HostStatus)
    end

    test "rejects invalid payloads" do
      assert {:ok, host} = Hosts.create_agent(%{"name" => "sync-status-invalid-host"})

      assert {:error, :invalid_payload} = SyncStatuses.record_sync_result(host, %{})

      assert {:error, :invalid_payload} =
               SyncStatuses.record_sync_result(host, %{"results" => "bad"})

      assert {:error, :invalid_payload} =
               SyncStatuses.record_sync_result(host, %{"results" => ["bad"]})

      assert {:error, %Ecto.Changeset{}} =
               SyncStatuses.record_sync_result(host, %{
                 "results" => [
                   %{
                     "skill_name" => "agent-tools",
                     "metadata" => "not-a-map",
                     "status" => "failed"
                   }
                 ]
               })
    end
  end

  defp result(skill) do
    %{
      "skill_id" => skill.id,
      "skill_slug" => skill.slug,
      "skill_name" => skill.name,
      "status" => "installed"
    }
  end
end
