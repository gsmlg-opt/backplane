defmodule Backplane.Memory.Distill.MigrationTest do
  use Backplane.Memory.DataCase, async: false

  alias Backplane.Repo.Migrations.TrackDistilledObservations

  test "migration preserves old progress and marks only observations within its watermark" do
    Code.require_file(
      Application.app_dir(
        :backplane_system,
        "priv/repo/migrations/20261229000001_track_distilled_observations.exs"
      )
    )

    prefix = "distillation_receipts_#{System.unique_integer([:positive])}"
    repo().query!(~s|CREATE SCHEMA "#{prefix}"|)

    for table <- ~w(memory_distillations bpm_projected_observations bpm_events) do
      repo().query!(~s|CREATE TABLE "#{prefix}"."#{table}" (LIKE "#{table}" INCLUDING ALL)|)
    end

    repo().query!(~s|ALTER TABLE "#{prefix}".memory_distillations DROP COLUMN rerun_requested|)

    repo().query!("""
    INSERT INTO "#{prefix}".memory_distillations
      (subject_id, status, records_written, distilled_through_sequence, inserted_at, updated_at)
    VALUES ('processed', 'completed', 2, 3, now(), now()),
           ('untouched', 'failed', 0, 0, now(), now())
    """)

    for {subject, sequence} <- [
          {"processed", 1},
          {"processed", 2},
          {"processed", 3},
          {"processed", 5},
          {"untouched", 1}
        ] do
      repo().query!(
        """
        INSERT INTO "#{prefix}".bpm_projected_observations
          (event_id, subject_id, host_id, session_id, source_sequence, event_type, occurred_at,
           processing_version, input_revision, inserted_at, updated_at)
        VALUES (gen_random_uuid(), $1, 'host', 'session', $2, 'conversation.user_message', now(),
                'observations-v2', 'revision', now(), now())
        """,
        [subject, sequence]
      )
    end

    # v1 lifecycle projections containing only the event type were never passed
    # to the model, even when a later useful observation advanced the watermark.
    repo().query!("""
    UPDATE "#{prefix}".bpm_projected_observations
    SET content = event_type, message = event_type, processing_version = 'observations-v1'
    WHERE subject_id = 'processed' AND source_sequence = 2
    """)

    migrate(prefix, :forward, :up)

    assert [["processed", 1], ["processed", 3]] =
             repo().query!("""
             SELECT r.subject_id, o.source_sequence
             FROM "#{prefix}".memory_distillation_receipts AS r
             JOIN "#{prefix}".bpm_projected_observations AS o ON o.event_id = r.event_id
             ORDER BY 1, 2
             """).rows

    assert [["processed", "completed", 2, 3, false], ["untouched", "failed", 0, 0, false]] =
             repo().query!("""
             SELECT subject_id, status, records_written, distilled_through_sequence, rerun_requested
             FROM "#{prefix}".memory_distillations ORDER BY subject_id
             """).rows

    migrate(prefix, :forward, :down)

    assert [["processed", "completed", 2, 3], ["untouched", "failed", 0, 0]] =
             repo().query!("""
             SELECT subject_id, status, records_written, distilled_through_sequence
             FROM "#{prefix}".memory_distillations ORDER BY subject_id
             """).rows
  end

  defp migrate(prefix, direction, operation) do
    Ecto.Migration.Runner.run(
      repo(),
      repo().config(),
      20_261_229_000_001,
      TrackDistilledObservations,
      direction,
      operation,
      operation,
      prefix: prefix,
      log: false
    )
  end
end
