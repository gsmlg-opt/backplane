defmodule Backplane.Repo.Migrations.DiagnosticsResolutionIdentityTestRepo do
  use Ecto.Repo, otp_app: :backplane_system, adapter: Ecto.Adapters.Postgres
end

defmodule Backplane.Repo.Migrations.DiagnosticsResolutionIdentityTest do
  use ExUnit.Case, async: false

  @repo Backplane.Repo.Migrations.DiagnosticsResolutionIdentityTestRepo
  @version 20_261_202_000_002
  @migration Backplane.Repo.Migrations.ExtendDiagnosticsResolutions

  @migration_files [
    {20_261_129_000_000, "20261129000000_create_diagnostics_ingress.exs",
     Backplane.Repo.Migrations.CreateDiagnosticsIngress},
    {20_261_129_000_001, "20261129000001_create_diagnostics_projections.exs",
     Backplane.Repo.Migrations.CreateDiagnosticsProjections},
    {20_261_129_000_002, "20261129000002_create_diagnostics_analyses.exs",
     Backplane.Repo.Migrations.CreateDiagnosticsAnalyses},
    {20_261_129_000_003, "20261129000003_create_diagnostics_resolutions.exs",
     Backplane.Repo.Migrations.CreateDiagnosticsResolutions},
    {20_261_129_000_004, "20261129000004_distinguish_diagnostics_history.exs",
     Backplane.Repo.Migrations.DistinguishDiagnosticsHistory},
    {@version, "20261202000002_extend_diagnostics_resolutions.exs", @migration}
  ]

  setup_all do
    for {_, filename, _} <- @migration_files,
        do: Code.require_file(Path.join(migrations_path(), filename))

    :ok
  end

  setup do
    config =
      Application.fetch_env!(:backplane_system, Backplane.Repo)
      |> Keyword.delete(:pool)
      |> Keyword.put(:pool_size, 2)

    start_supervised!({@repo, config})
    prefix = "diagnostics_identity_#{System.unique_integer([:positive])}"
    @repo.query!(~s|CREATE SCHEMA "#{prefix}"|)
    @repo.query!(~s|CREATE TABLE "#{prefix}".skill_hosts (id uuid PRIMARY KEY)|)

    on_exit(fn ->
      {:ok, pid} = @repo.start_link(config)

      try do
        @repo.query!(~s|DROP SCHEMA "#{prefix}" CASCADE|)
      after
        GenServer.stop(pid)
      end
    end)

    %{prefix: prefix}
  end

  test "fresh migration and rollback work in an isolated schema", c do
    assert @version in Ecto.Migrator.run(@repo, migrations(), :up,
             prefix: c.prefix,
             all: true,
             log: false
           )

    assert @repo.query!(~s|SELECT count(*) FROM "#{c.prefix}".diagnostics_resolutions|).rows == [
             [0]
           ]

    assert :ok = Ecto.Migrator.down(@repo, @version, @migration, prefix: c.prefix, log: false)
    assert :ok = Ecto.Migrator.up(@repo, @version, @migration, prefix: c.prefix, log: false)
  end

  test "upgrade preserves unverifiable facts and audits a clean active successor", c do
    assert [_ | _] =
             Ecto.Migrator.run(@repo, migrations(), :up,
               prefix: c.prefix,
               to: @version - 1,
               log: false
             )

    legacy = seed_resolution(c.prefix, "environment_failure", nil, 1)

    config =
      seed_resolution(c.prefix, "configuration_or_compatibility", String.duplicate("a", 40), 2)

    code = seed_resolution(c.prefix, "software_defect", String.duplicate("b", 40), 3)

    environment_sha =
      seed_resolution(c.prefix, "environment_failure", String.duplicate("c", 40), 4)

    upstream_sha = seed_resolution(c.prefix, "upstream_failure", String.duplicate("d", 40), 5)
    unsupported = [legacy, config, environment_sha, upstream_sha]
    prior = for row <- unsupported ++ [code], into: %{}, do: {row, snapshot(c.prefix, row)}

    assert :ok = Ecto.Migrator.up(@repo, @version, @migration, prefix: c.prefix, log: false)

    for previous <- unsupported do
      assert snapshot(c.prefix, previous) == Map.put(prior[previous], "active", false)

      %{rows: [[new_id, "not_added", "proposed", "not_observed", "insufficient_coverage", nil]]} =
        @repo.query!(
          """
          SELECT id, test_state, implementation_state, deployment_state, observation_state, activation_at
          FROM "#{c.prefix}".diagnostics_resolutions WHERE active AND supersedes_id = $1
          """,
          [previous]
        )

      assert @repo.query!(
               ~s|SELECT count(*) FROM "#{c.prefix}".diagnostics_resolution_checks WHERE resolution_id = $1|,
               [previous]
             ).rows == [[1]]

      assert @repo.query!(
               ~s|SELECT count(*) FROM "#{c.prefix}".diagnostics_resolution_runs WHERE resolution_id = $1|,
               [previous]
             ).rows == [[1]]

      assert @repo.query!(
               ~s|SELECT count(*) FROM "#{c.prefix}".diagnostics_resolution_runs WHERE resolution_id = $1|,
               [new_id]
             ).rows == [[0]]

      assert @repo.query!(
               """
               SELECT i.status, report.body->>'status', report.body->'resolution'->>'id', report.revision
               FROM "#{c.prefix}".diagnostics_issues i
               JOIN "#{c.prefix}".diagnostics_reports report ON report.issue_id = i.id
               JOIN "#{c.prefix}".diagnostics_resolutions r ON r.issue_id = i.id
               WHERE r.id = $1
               """,
               [new_id]
             ).rows == [["observing", "observing", to_string(new_id), 8]]

      assert @repo.query!(
               """
               SELECT count(*) FROM "#{c.prefix}".diagnostics_management_actions
               WHERE entity_id IN ($1, $2) AND actor = 'diagnostics-identity-upgrade'
               """,
               [previous, new_id]
             ).rows == [[2]]
    end

    assert snapshot(c.prefix, code) == prior[code]

    assert @repo.query!(
             ~s|SELECT count(*) FROM "#{c.prefix}".diagnostics_resolutions WHERE active|
           ).rows == [[5]]

    assert :ok = Ecto.Migrator.down(@repo, @version, @migration, prefix: c.prefix, log: false)

    assert @repo.query!(
             ~s|SELECT count(*) FROM "#{c.prefix}".diagnostics_resolutions WHERE active|
           ).rows == [[5]]

    assert @repo.query!(~s|SELECT count(*) FROM "#{c.prefix}".diagnostics_resolution_checks|).rows ==
             [[5]]
  end

  defp seed_resolution(prefix, category, sha, fingerprint) do
    %{rows: [[issue_id]]} =
      @repo.query!(
        """
        INSERT INTO "#{prefix}".diagnostics_issues
          (fingerprint, fingerprint_version, category, severity, status, first_seen_at, last_seen_at)
        VALUES ($1, 1, $2, 'high', 'resolved', NOW(), NOW()) RETURNING id
        """,
        [to_string(fingerprint), category]
      )

    %{rows: [[id]]} =
      @repo.query!(
        """
        INSERT INTO "#{prefix}".diagnostics_resolutions
          (issue_id, repository, fix_sha, change_identity, releases, source_ids, workload, min_runs,
           min_seconds, test_state, implementation_state, deployment_state, observation_state,
           active, activation_at, deployed_at, inserted_at, updated_at)
        VALUES ($1, 'fixture/app', $2, 'manual description', ARRAY['same'], ARRAY['source'], 'fixture', 1,
          0, 'fixed_in_test', 'merged', 'observed_on_source', 'healthy_observation', true,
          NOW(), NOW(), NOW(), NOW()) RETURNING id
        """,
        [issue_id, sha]
      )

    @repo.query!(
      """
      INSERT INTO "#{prefix}".diagnostics_resolution_checks
        (resolution_id, state, evidence_reference, actor, checked_at)
      VALUES ($1, 'fixed_in_test', 'historical:suite', 'operator', NOW())
      """,
      [id]
    )

    @repo.query!(
      """
      INSERT INTO "#{prefix}".diagnostics_resolution_runs
        (resolution_id, source_id, run_id, outcome, observed_at)
      VALUES ($1, 'source', 'historical-run', 'success', NOW())
      """,
      [id]
    )

    @repo.query!(
      """
      INSERT INTO "#{prefix}".diagnostics_reports
        (issue_id, revision, change, body, inserted_at, updated_at)
      VALUES ($1, 7, 'verification_changed', '{"status":"resolved"}', NOW(), NOW())
      """,
      [issue_id]
    )

    id
  end

  defp snapshot(prefix, id) do
    %{rows: [[row]]} =
      @repo.query!(
        """
        SELECT to_jsonb(r) - 'config_digest' - 'supersedes_id'
        FROM "#{prefix}".diagnostics_resolutions r WHERE id = $1
        """,
        [id]
      )

    row
  end

  defp migrations,
    do: Enum.map(@migration_files, fn {version, _, module} -> {version, module} end)

  defp migrations_path,
    do: Application.app_dir(:backplane_system, "priv/repo/migrations")
end
