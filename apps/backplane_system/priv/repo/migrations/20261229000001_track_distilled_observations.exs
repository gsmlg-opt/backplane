defmodule Backplane.Repo.Migrations.TrackDistilledObservations do
  use Ecto.Migration

  def up do
    alter table(:memory_distillations) do
      add :rerun_requested, :boolean, null: false, default: false
    end

    create table(:memory_distillation_receipts, primary_key: false) do
      add :subject_id,
          references(:memory_distillations,
            column: :subject_id,
            type: :text,
            on_delete: :delete_all
          ),
          primary_key: true

      add :event_id, :uuid, primary_key: true
      add :inserted_at, :utc_datetime_usec, null: false
    end

    # Preserve the progress known by the previous release without scheduling
    # historical model work. Future arrivals are tracked by event identity.
    execute """
    INSERT INTO #{qualified("memory_distillation_receipts")} (subject_id, event_id, inserted_at)
    SELECT d.subject_id, o.event_id, NOW()
    FROM #{qualified("memory_distillations")} AS d
    JOIN #{qualified("bpm_projected_observations")} AS o ON o.subject_id = d.subject_id
    LEFT JOIN #{qualified("bpm_events")} AS event ON event.id = o.event_id
    WHERE o.source_sequence <= d.distilled_through_sequence
      AND (
        COALESCE(o.content, o.message, '') IS DISTINCT FROM o.event_type
        OR event.payload #> '{source,tool_input}' NOT IN
          ('null'::jsonb, '\"\"'::jsonb, '{}'::jsonb, '[]'::jsonb)
      )
    """
  end

  def down do
    drop table(:memory_distillation_receipts)

    alter table(:memory_distillations) do
      remove :rerun_requested
    end
  end

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{String.replace(to_string(identifier), "\"", "\"\"")}")
    end)
  end
end
