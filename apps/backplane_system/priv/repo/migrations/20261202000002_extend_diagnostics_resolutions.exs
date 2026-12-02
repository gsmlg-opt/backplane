defmodule Backplane.Repo.Migrations.ExtendDiagnosticsResolutions do
  use Ecto.Migration

  def up do
    alter table(:diagnostics_resolutions) do
      add :config_digest, :text
      add :supersedes_id, references(:diagnostics_resolutions, on_delete: :restrict)
    end

    flush()
    [[schema]] = repo().query!("SELECT COALESCE($1::text, current_schema())", [prefix()]).rows
    resolutions = qualified(schema, "diagnostics_resolutions")
    issues = qualified(schema, "diagnostics_issues")
    actions = qualified(schema, "diagnostics_management_actions")
    reports = qualified(schema, "diagnostics_reports")

    # Preserve the original verification and recurrence facts in the predecessor.
    # A description-only deployment conclusion requires a fresh verified scope.
    execute("""
    WITH unsupported AS (
      UPDATE #{resolutions} r SET active = false
      FROM #{issues} i
      WHERE r.issue_id = i.id AND r.active
        AND (r.fix_sha IS NULL OR i.category IN
             ('configuration_or_compatibility', 'environment_failure', 'upstream_failure'))
        AND (r.activation_at IS NOT NULL OR r.deployed_at IS NOT NULL
             OR r.deployment_state <> 'not_observed'
             OR r.observation_state = 'healthy_observation')
      RETURNING r.*
    ), replacement AS (
      INSERT INTO #{resolutions}
        (issue_id, repository, fix_sha, fix_reference, change_identity, releases, source_ids,
         workload, min_runs, min_seconds, test_state, implementation_state, deployment_state,
         observation_state, active, supersedes_id, inserted_at, updated_at)
      SELECT issue_id, repository, fix_sha, fix_reference, change_identity, releases, source_ids,
         workload, min_runs, min_seconds, 'not_added', 'proposed', 'not_observed',
         'insufficient_coverage', true, id, NOW(), NOW()
      FROM unsupported
      RETURNING *
    ), corrected_issues AS (
      UPDATE #{issues} i SET status = CASE WHEN i.status = 'resolved' THEN 'observing' ELSE i.status END
      FROM replacement r WHERE i.id = r.issue_id
      RETURNING i.id, i.status
    ), retired_audit AS (
      INSERT INTO #{actions} (issue_id, entity_id, action, actor, recorded_at)
      SELECT issue_id, supersedes_id, 'resolution_superseded', 'diagnostics-identity-upgrade', NOW()
      FROM replacement
    ), replacement_audit AS (
      INSERT INTO #{actions} (issue_id, entity_id, action, actor, recorded_at)
      SELECT issue_id, id, 'resolution_identity_revalidation', 'diagnostics-identity-upgrade', NOW()
      FROM replacement
    )
    UPDATE #{reports} report
    SET revision = report.revision + 1, change = 'verification_changed', updated_at = NOW(),
        body = report.body || jsonb_build_object(
          'status', issue.status,
          'resolution', jsonb_build_object(
            'id', r.id, 'supersedes_id', r.supersedes_id, 'repository', r.repository,
            'fix_sha', r.fix_sha, 'config_digest', r.config_digest, 'releases', r.releases,
            'source_ids', r.source_ids, 'workload', r.workload, 'test_state', r.test_state,
            'implementation_state', r.implementation_state, 'deployment_state', r.deployment_state,
            'observation_state', r.observation_state, 'coverage', jsonb_build_object('runs', 0, 'healthy', 0)))
    FROM replacement r JOIN corrected_issues issue ON issue.id = r.issue_id
    WHERE report.issue_id = r.issue_id
    """)
  end

  def down do
    # Replacement history remains valid after rollback of the optional identity columns.
    alter table(:diagnostics_resolutions) do
      remove :supersedes_id
      remove :config_digest
    end
  end

  defp qualified(schema, name), do: quote_identifier(schema) <> "." <> quote_identifier(name)
  defp quote_identifier(value), do: "\"" <> String.replace(value, "\"", "\"\"") <> "\""
end
