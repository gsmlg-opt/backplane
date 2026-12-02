defmodule Backplane.Diagnostics.ResolutionsTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Backplane.Diagnostics.{
    Events,
    Issues,
    Projector,
    ReportScheduler,
    Reports,
    Resolutions,
    Sources
  }

  alias Backplane.DiagnosticsClient.{Envelope, Receipt}
  alias Backplane.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @source "resolution-test-source"
  @fix_sha String.duplicate("b", 40)
  @old_sha String.duplicate("a", 40)

  setup tags do
    if tags[:unboxed] do
      :ok
    else
      BackplaneDataCase.setup_sandbox(Repo, tags)

      %{rows: [[id]]} =
        Repo.query!(
          "INSERT INTO skill_hosts (name,inserted_at,updated_at) VALUES ('resolution-host', NOW(), NOW()) RETURNING id"
        )

      host = Ecto.UUID.load!(id)
      assert {:ok, _} = Sources.register(host, %{id: @source, application: "test"})
      %{host: host, at: DateTime.utc_now()}
    end
  end

  test "tests, deployed coverage, recurrence and late old builds remain distinct", %{
    host: host,
    at: at
  } do
    project(host, anomaly(1, "old", @old_sha, DateTime.add(at, -60, :second)))
    assert [issue] = Issues.list()
    assert {:ok, :refreshed} = ReportScheduler.drain_once()
    assert %Reports.Report{revision: 1, body: %{} = report} = Reports.get(issue.id)
    assert report["issue_id"] == issue.id

    assert {:ok, resolution} =
             Resolutions.propose(
               issue.id,
               %{
                 repository: "fixture/app",
                 fix_sha: @fix_sha,
                 source_ids: [@source],
                 releases: ["fixed"],
                 workload: "regression-fixture",
                 min_runs: 2,
                 min_seconds: 5
               },
               "admin"
             )

    assert {:ok, _} = Resolutions.record_check(resolution.id, "reproduced", "fixture:v1", "admin")

    assert {:ok, _} =
             Resolutions.record_check(resolution.id, "fixed_in_test", "suite:fixed", "admin")

    assert {:ok, ready} = Resolutions.implementation(resolution.id, "merged", "admin")
    assert ready.deployment_state == "not_observed"
    assert ready.observation_state == "insufficient_coverage"
    assert Issues.get(issue.id).status == "open"

    observed_at = DateTime.add(ready.activation_at, 1, :second)
    project(host, terminal(2, "run-a", "fixed", @fix_sha, observed_at))
    assert Issues.get(issue.id).status == "observing"
    assert Resolutions.coverage(resolution.id).healthy == 1

    project(host, terminal(3, "run-b", "fixed", @fix_sha, DateTime.add(observed_at, 6, :second)))
    assert Issues.get(issue.id).status == "resolved"
    assert Resolutions.coverage(resolution.id).healthy == 2
    assert Resolutions.get(resolution.id).observation_state == "healthy_observation"

    project(host, anomaly(4, "old", @old_sha, DateTime.add(at, -30, :second)))
    assert Issues.get(issue.id).status == "resolved"
    assert Resolutions.get(resolution.id).recurrence_event_key == nil

    previous_revision = Reports.get(issue.id).revision
    repeated = project(host, anomaly(5, "fixed", @fix_sha, DateTime.add(observed_at, 8, :second)))
    assert Issues.get(issue.id).status == "reopened"

    assert %Resolutions.Resolution{recurrence_event_key: key, observation_state: "recurred"} =
             Resolutions.get(resolution.id)

    assert key == repeated.id
    assert Reports.get(issue.id).revision > previous_revision
    next_revision = Reports.get(issue.id).revision + 1
    assert {:ok, :refreshed} = ReportScheduler.drain_once()
    assert %Reports.Report{revision: ^next_revision, change: "reopened"} = Reports.get(issue.id)
  end

  test "configuration coverage requires the deployed digest and complete matching scope", ctx do
    digest_a = String.duplicate("a", 64)
    digest_b = String.duplicate("b", 64)
    initial = configuration(anomaly(1, "same", @old_sha, ctx.at), digest_a)
    project(ctx.host, initial)
    [issue] = Issues.list()

    assert {:ok, fix} =
             Resolutions.propose(
               issue.id,
               fix_attrs(%{
                 fix_sha: nil,
                 config_digest: digest_b,
                 change_identity: "deploy manifest B"
               }),
               "admin"
             )

    ready = activate(fix)
    assert ready.deployment_state == "not_observed"
    assert Reports.get(issue.id).body["resolution"]["deployment_state"] == "not_observed"
    at = DateTime.add(ready.activation_at, 1, :second)

    invalid = [
      terminal(2, "old-config", "same", @old_sha, at) |> configuration(digest_a),
      terminal(3, "missing-config", "same", @old_sha, at),
      terminal(4, "wrong-repository", "same", @old_sha, at)
      |> configuration(digest_b)
      |> put_in(["version", "repository"], "other/app"),
      terminal(5, "wrong-workload", "same", @old_sha, at)
      |> configuration(digest_b)
      |> put_in(["result", "workload"], "other-workload"),
      terminal(6, "sampled", "same", @old_sha, at)
      |> configuration(digest_b)
      |> put_in(["quality", "sampled"], true),
      terminal(7, "truncated", "same", @old_sha, at)
      |> configuration(digest_b)
      |> put_in(["quality", "truncated"], true)
    ]

    for event <- invalid, do: project(ctx.host, event)
    assert Resolutions.coverage(fix.id).runs == 0
    assert Resolutions.get(fix.id).deployment_state == "not_observed"

    other_source = @source <> "-other"
    assert {:ok, _} = Sources.register(ctx.host, %{id: other_source, application: "test"})

    terminal(1, "wrong-source", "same", @old_sha, at)
    |> configuration(digest_b)
    |> Map.put("source_id", other_source)
    |> then(&project(ctx.host, &1))

    assert Resolutions.coverage(fix.id).runs == 0

    for {n, seconds} <- [{8, 1}, {9, 7}] do
      project(
        ctx.host,
        terminal(n, "valid-#{n}", "same", @old_sha, DateTime.add(at, seconds, :second))
        |> configuration(digest_b)
      )
    end

    assert Issues.get(issue.id).status == "resolved"
    assert Resolutions.coverage(fix.id).healthy == 2
    assert Reports.get(issue.id).body["status"] == "resolved"
    assert Reports.get(issue.id).body["resolution"]["observation_state"] == "healthy_observation"

    project(ctx.host, configuration(anomaly(10, "same", @old_sha, at), digest_a))
    assert Issues.get(issue.id).status == "resolved"
    project(ctx.host, configuration(anomaly(11, "same", @old_sha, at), digest_b))
    assert Issues.get(issue.id).status == "reopened"
    assert Reports.get(issue.id).body["status"] == "reopened"
  end

  test "external environment and upstream recovery require their own evidence contract", ctx do
    digest = String.duplicate("b", 64)

    for {category, base} <- [{"environment_failure", 1}, {"upstream_failure", 5}] do
      project(
        ctx.host,
        anomaly(base, "same", @old_sha, ctx.at)
        |> put_in(["result", "error_class"], category)
      )

      issue = Enum.find(Issues.list(), &(&1.category == category))

      assert {:ok, original} =
               Resolutions.propose(
                 issue.id,
                 fix_attrs(%{fix_sha: nil, change_identity: "updated external service"}),
                 "admin"
               )

      Enum.reduce(
        [
          %{fix_sha: nil, change_identity: "updated external service"},
          %{fix_sha: @fix_sha},
          %{fix_sha: nil, config_digest: digest}
        ],
        original,
        fn attrs, previous ->
          assert {:ok, fix} = Resolutions.replace(previous.id, fix_attrs(attrs), "admin")
          ready = activate(fix)
          assert ready.activation_at == nil
          n = base + length(Resolutions.history(issue.id)) - 1

          terminal(n, "external-healthy-#{n}", "same", @fix_sha, DateTime.add(ctx.at, 2, :second))
          |> put_in(["version", "config_digest"], digest)
          |> then(&project(ctx.host, &1))

          assert Resolutions.get(fix.id).deployment_state == "not_observed"
          assert Resolutions.coverage(fix.id).runs == 0
          assert Issues.get(issue.id).status != "resolved"
          fix
        end
      )
    end
  end

  test "run quality accumulated before completion and preactivation runs cannot verify a fix",
       ctx do
    project(ctx.host, anomaly(1, "old", @old_sha, ctx.at))
    [issue] = Issues.list()
    assert {:ok, fix} = Resolutions.propose(issue.id, fix_attrs(), "admin")
    ready = activate(fix)
    at = DateTime.add(ready.activation_at, 1, :second)

    for {start_n, finish_n, run, quality, started_at} <- [
          {2, 3, "sampled-earlier", %{"sampled" => true}, at},
          {4, 5, "truncated-earlier", %{"truncated" => true}, at},
          {6, 7, "gap-earlier", %{"source_gap" => 1}, at},
          {8, 9, "started-earlier", %{}, DateTime.add(ready.activation_at, -1, :second)}
        ] do
      terminal(start_n, run, "same", @fix_sha, started_at)
      |> Map.put("event_type", "run_started")
      |> put_in(["result", "outcome"], "waiting")
      |> Map.update!("quality", &Map.merge(&1, quality))
      |> then(&project(ctx.host, &1))

      terminal(finish_n, run, "same", @fix_sha, DateTime.add(at, 2, :second))
      |> put_in(["subject", "revision"], 2)
      |> then(&project(ctx.host, &1))
    end

    assert Resolutions.coverage(fix.id).runs == 0

    project(
      ctx.host,
      terminal(11, "sequence-gap", "same", @fix_sha, DateTime.add(at, 3, :second))
    )

    assert Resolutions.coverage(fix.id).runs == 0
  end

  test "a second fix preserves recurrence history and begins its own verification", ctx do
    project(ctx.host, anomaly(1, "old", @old_sha, ctx.at))
    [issue] = Issues.list()

    assert {:ok, fix_a} =
             Resolutions.propose(issue.id, fix_attrs(%{min_runs: 1, min_seconds: 0}), "admin")

    ready_a = activate(fix_a)
    at_a = DateTime.add(ready_a.activation_at, 1, :second)
    project(ctx.host, terminal(2, "a-success", "same", @fix_sha, at_a))
    assert Issues.get(issue.id).status == "resolved"
    project(ctx.host, anomaly(3, "same", @fix_sha, DateTime.add(at_a, 1, :second)))
    assert Issues.get(issue.id).status == "reopened"
    recurred_a = Resolutions.get(fix_a.id)
    report_a = Reports.get(issue.id)

    sha_b = String.duplicate("c", 40)

    assert {:ok, fix_b} =
             Resolutions.replace(
               fix_a.id,
               fix_attrs(%{fix_sha: sha_b, min_runs: 1, min_seconds: 0}),
               "admin"
             )

    assert fix_b.supersedes_id == fix_a.id
    assert Resolutions.for_issue(issue.id).id == fix_b.id
    assert Resolutions.coverage(fix_b.id).runs == 0
    assert %{active: false, recurrence_event_key: recurrence} = Resolutions.get(fix_a.id)
    assert recurrence == recurred_a.recurrence_event_key
    assert Resolutions.coverage(fix_a.id).healthy == 1
    assert Repo.get_by!(Resolutions.Check, resolution_id: fix_a.id).state == "fixed_in_test"
    assert Reports.get(issue.id).revision > report_a.revision
    assert Reports.get(issue.id).body["resolution"]["id"] == fix_b.id
    assert {:error, :not_found} = Resolutions.record_check(fix_a.id, "failed", "late:a", "admin")

    ready_b = activate(fix_b)
    at_b = DateTime.add(ready_b.activation_at, 1, :second)

    terminal(4, "a-success", "same", sha_b, at_b)
    |> put_in(["subject", "revision"], 2)
    |> then(&project(ctx.host, &1))

    project(ctx.host, anomaly(5, "same", @fix_sha, at_b))
    assert Resolutions.coverage(fix_b.id).runs == 0
    assert Resolutions.get(fix_b.id).recurrence_event_key == nil
    assert Issues.get(issue.id).status == "fixing"
    project(ctx.host, terminal(6, "b-success", "same", sha_b, at_b))
    assert Issues.get(issue.id).status == "resolved"
    assert Reports.get(issue.id).body["status"] == "resolved"
    assert Resolutions.get(fix_a.id).observation_state == "recurred"

    anomaly(7, "same", sha_b, at_b)
    |> put_in(["subject", "run_id"], "b-success")
    |> Map.update!("result", &Map.delete(&1, "workload"))
    |> then(&project(ctx.host, &1))

    assert Issues.get(issue.id).status == "reopened"
    assert Resolutions.get(fix_b.id).observation_state == "recurred"
  end

  test "verification changes retain deployment and coverage facts while restarting observation",
       ctx do
    project(ctx.host, anomaly(1, "old", @old_sha, ctx.at))
    [issue] = Issues.list()

    assert {:ok, fix} =
             Resolutions.propose(issue.id, fix_attrs(%{min_runs: 1, min_seconds: 0}), "admin")

    activate(fix)
    project(ctx.host, terminal(2, "before-recheck", "same", @fix_sha, DateTime.utc_now()))
    deployed = Resolutions.get(fix.id)
    assert Issues.get(issue.id).status == "resolved"
    assert Resolutions.coverage(fix.id).healthy == 1

    assert {:ok, failed} =
             Resolutions.record_check(fix.id, "failed", "suite:later-failure", "admin")

    assert failed.activation_at == nil
    assert failed.deployed_at == deployed.deployed_at
    assert failed.deployment_state == "observed_on_source"
    assert Resolutions.coverage(fix.id).healthy == 1

    assert Repo.aggregate(
             from(row in Resolutions.Observation, where: row.resolution_id == ^fix.id),
             :count
           ) == 1

    assert Issues.get(issue.id).status == "observing"
    assert Reports.get(issue.id).body["status"] == "observing"

    assert {:ok, ready} =
             Resolutions.record_check(fix.id, "fixed_in_test", "suite:rechecked", "admin")

    assert DateTime.after?(ready.activation_at, deployed.activation_at)
    assert Resolutions.coverage(fix.id).runs == 0
    project(ctx.host, terminal(3, "after-recheck", "same", @fix_sha, DateTime.utc_now()))
    assert Issues.get(issue.id).status == "resolved"
    assert Resolutions.coverage(fix.id).healthy == 1

    assert Repo.aggregate(
             from(row in Resolutions.Observation, where: row.resolution_id == ^fix.id),
             :count
           ) == 2
  end

  for quality <- [%{"source_gap" => 1}, %{"sampled" => true}, %{"truncated" => true}] do
    @late_quality quality
    test "late #{inspect(quality)} evidence removes a credited run from effective coverage",
         ctx do
      project(ctx.host, anomaly(1, "old", @old_sha, ctx.at))
      [issue] = Issues.list()

      assert {:ok, fix} =
               Resolutions.propose(issue.id, fix_attrs(%{min_runs: 2, min_seconds: 0}), "admin")

      ready = activate(fix)
      at = DateTime.add(ready.activation_at, 1, :second)
      project(ctx.host, terminal(2, "first", "same", @fix_sha, at))
      deployed = Resolutions.get(fix.id)
      assert Resolutions.coverage(fix.id).healthy == 1

      terminal(3, "first", "same", @fix_sha, DateTime.add(at, 1, :second))
      |> Map.put("event_type", "run_progress")
      |> put_in(["result", "outcome"], "waiting")
      |> Map.update!("quality", &Map.merge(&1, @late_quality))
      |> then(&project(ctx.host, &1))

      assert Resolutions.coverage(fix.id).healthy == 0

      assert Repo.get_by!(Resolutions.Observation, resolution_id: fix.id, run_id: "first").outcome ==
               "success"

      assert Resolutions.get(fix.id).deployed_at == deployed.deployed_at
      assert Reports.get(issue.id).body["resolution"]["coverage"]["healthy"] == 0
      project(ctx.host, terminal(4, "second", "same", @fix_sha, DateTime.add(at, 2, :second)))
      assert Issues.get(issue.id).status == "observing"
      assert Resolutions.coverage(fix.id).healthy == 1
      assert Resolutions.get(fix.id).recurrence_event_key == nil
      assert Reports.get(issue.id).body["status"] == "observing"
    end
  end

  test "late source gaps invalidate a resolved observation without claiming recurrence or rewriting history",
       ctx do
    project(ctx.host, anomaly(1, "old", @old_sha, ctx.at))
    [issue] = Issues.list()

    assert {:ok, fix_a} =
             Resolutions.propose(issue.id, fix_attrs(%{min_runs: 1, min_seconds: 0}), "admin")

    ready = activate(fix_a)
    at = DateTime.add(ready.activation_at, 1, :second)
    project(ctx.host, terminal(2, "first", "same", @fix_sha, at))
    deployed = Resolutions.get(fix_a.id)
    assert Issues.get(issue.id).status == "resolved"
    prior_report = Reports.get(issue.id)

    gap =
      terminal(3, "first", "same", @fix_sha, DateTime.add(at, 1, :second))
      |> Map.put("event_type", "source_gap")
      |> put_in(["result", "outcome"], "unknown_outcome")
      |> put_in(["quality", "source_gap"], 1)

    project(ctx.host, gap)
    incomplete = Resolutions.get(fix_a.id)
    assert Issues.get(issue.id).status == "observing"
    assert incomplete.observation_state == "insufficient_coverage"
    assert incomplete.deployment_state == deployed.deployment_state
    assert incomplete.deployed_at == deployed.deployed_at
    assert incomplete.recurrence_event_key == nil
    assert Resolutions.coverage(fix_a.id).healthy == 0
    assert Reports.get(issue.id).revision > prior_report.revision
    assert Reports.get(issue.id).body["status"] == "observing"
    assert Reports.get(issue.id).body["resolution"]["coverage"]["healthy"] == 0
    count = Repo.aggregate(Resolutions.ManagementAction, :count)
    project(ctx.host, %{gap | "event_id" => "second-gap", "source_sequence" => 4})
    assert Repo.aggregate(Resolutions.ManagementAction, :count) == count

    sha_b = String.duplicate("c", 40)

    assert {:ok, fix_b} =
             Resolutions.replace(
               fix_a.id,
               fix_attrs(%{fix_sha: sha_b, min_runs: 1, min_seconds: 0}),
               "admin"
             )

    ready_b = activate(fix_b)
    at_b = DateTime.add(ready_b.activation_at, 1, :second)
    project(ctx.host, terminal(5, "new-fix", "same", sha_b, at_b))
    assert Issues.get(issue.id).status == "resolved"
    count = Repo.aggregate(Resolutions.ManagementAction, :count)
    project(ctx.host, %{gap | "event_id" => "old-fix-gap", "source_sequence" => 6})
    assert Issues.get(issue.id).status == "resolved"
    assert Resolutions.coverage(fix_b.id).healthy == 1
    assert Resolutions.get(fix_b.id).recurrence_event_key == nil
    assert Repo.aggregate(Resolutions.ManagementAction, :count) == count
    assert Resolutions.get(fix_a.id).active == false

    assert Repo.get_by!(Resolutions.Observation, resolution_id: fix_a.id, run_id: "first").outcome ==
             "success"

    assert Repo.get_by!(Resolutions.Check, resolution_id: fix_a.id).state == "fixed_in_test"
  end

  test "invalid correction and a failed audit roll back the entire active switch", ctx do
    project(ctx.host, anomaly(1, "old", @old_sha, ctx.at))
    [issue] = Issues.list()
    assert {:ok, previous} = Resolutions.propose(issue.id, fix_attrs(), "admin")
    count = Repo.aggregate(Resolutions.ManagementAction, :count)

    assert {:error, %Ecto.Changeset{}} =
             Resolutions.replace(previous.id, fix_attrs(%{fix_sha: "bad"}), "admin")

    assert Resolutions.for_issue(issue.id).id == previous.id
    assert Repo.aggregate(Resolutions.ManagementAction, :count) == count

    assert_raise FunctionClauseError, fn ->
      Resolutions.replace(previous.id, fix_attrs(), "")
    end

    assert Resolutions.for_issue(issue.id).id == previous.id
    assert length(Resolutions.history(issue.id)) == 1
    assert Repo.aggregate(Resolutions.ManagementAction, :count) == count

    assert {:ok, corrected} =
             Resolutions.replace(previous.id, fix_attrs(%{releases: ["corrected"]}), "admin")

    assert corrected.supersedes_id == previous.id
    assert Resolutions.get(previous.id).releases == ["same"]
  end

  @tag :unboxed
  test "concurrent replacements on independent connections keep one active revision and audit" do
    issue =
      Sandbox.unboxed_run(Repo, fn ->
        now = DateTime.utc_now()

        Repo.insert!(%Issues.Issue{
          fingerprint: String.replace(Ecto.UUID.generate(), "-", ""),
          fingerprint_version: 1,
          category: "software_defect",
          severity: "high",
          first_seen_at: now,
          last_seen_at: now
        })
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        ids =
          Repo.all(
            from row in Resolutions.Resolution, where: row.issue_id == ^issue.id, select: row.id
          )

        Repo.delete_all(from row in Resolutions.Check, where: row.resolution_id in ^ids)

        Repo.delete_all(
          from row in Resolutions.ManagementAction, where: row.issue_id == ^issue.id
        )

        for id <- Enum.sort(ids, :desc),
            do: Repo.delete_all(from row in Resolutions.Resolution, where: row.id == ^id)

        Repo.delete_all(from row in Reports.Notification, where: row.issue_id == ^issue.id)
        Repo.delete_all(from row in Reports.Report, where: row.issue_id == ^issue.id)

        Repo.delete_all(
          from row in Backplane.Diagnostics.Evidence.Bundle, where: row.issue_id == ^issue.id
        )

        Repo.delete!(issue)
      end)
    end)

    previous =
      Sandbox.unboxed_run(Repo, fn ->
        assert {:ok, fix} = Resolutions.propose(issue.id, fix_attrs(), "admin")
        fix
      end)

    parent = self()
    supervisor = start_supervised!(Task.Supervisor)

    tasks =
      for suffix <- ["first", "second"] do
        Task.Supervisor.async_nolink(supervisor, fn ->
          Sandbox.unboxed_run(Repo, fn ->
            %{rows: [[connection]]} = Repo.query!("SELECT pg_backend_pid()")
            send(parent, {:ready, connection})

            receive do
              :go -> Resolutions.replace(previous.id, fix_attrs(%{releases: [suffix]}), "admin")
            after
              5_000 -> exit(:timed_out)
            end
          end)
        end)
      end

    connections =
      for _ <- tasks do
        assert_receive {:ready, connection}, 5_000
        connection
      end

    assert length(Enum.uniq(connections)) == 2
    for task <- tasks, do: send(task.pid, :go)
    results = Task.await_many(tasks, 10_000)
    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert {:error, :superseded} in results

    Sandbox.unboxed_run(Repo, fn ->
      history = Resolutions.history(issue.id)
      assert length(history) == 2
      assert Enum.count(history, & &1.active) == 1

      assert Repo.aggregate(
               from(row in Resolutions.ManagementAction, where: row.issue_id == ^issue.id),
               :count
             ) == 3
    end)
  end

  defp fix_attrs(overrides \\ %{}) do
    Map.merge(
      %{
        repository: "fixture/app",
        fix_sha: @fix_sha,
        releases: ["same"],
        source_ids: [@source],
        workload: "regression-fixture",
        min_runs: 2,
        min_seconds: 5
      },
      overrides
    )
  end

  defp activate(fix) do
    assert {:ok, _} = Resolutions.record_check(fix.id, "fixed_in_test", "suite:fixed", "admin")
    assert {:ok, ready} = Resolutions.implementation(fix.id, "merged", "admin")
    ready
  end

  defp configuration(event, digest) do
    event
    |> put_in(["version", "config_digest"], digest)
    |> put_in(["result", "error_class"], "configuration_or_compatibility")
  end

  defp anomaly(n, release, sha, date) do
    event(n, "exception", "failure-#{n}", release, sha, date, "failure")
    |> Map.put("evidence", %{
      "exception" => %{"type" => "FixtureError", "code" => "fixture_error"}
    })
  end

  defp terminal(n, run, release, sha, date),
    do: event(n, "run_finished", run, release, sha, date, "success")

  defp event(n, type, run, release, sha, observed, outcome) do
    %{
      "schema_version" => 1,
      "event_type" => type,
      "event_id" => "event-#{n}",
      "source_id" => @source,
      "application" => "test",
      "producer_epoch" => "boot",
      "source_sequence" => n,
      "occurred_at" => DateTime.to_iso8601(observed),
      "subject" => %{"run_id" => run, "revision" => 1},
      "version" => %{"release" => release, "git_sha" => sha, "repository" => "fixture/app"},
      "result" => %{
        "outcome" => outcome,
        "phase" => "test",
        "workload" => "regression-fixture",
        "error_class" => "software_defect"
      },
      "quality" => %{"redaction_policy_version" => 1}
    }
  end

  defp project(host, event) do
    {:ok, _, digest} = Envelope.seal(event)

    assert %{"receipts" => [%{"status" => "stored"}]} =
             Events.ingest(host, "batch", [Receipt.entry(event, digest)])

    stored =
      Repo.get_by!(Events.Event, source_id: event["source_id"], event_id: event["event_id"])

    assert {:ok, :processed} = Projector.project(stored.id)
    stored
  end
end
