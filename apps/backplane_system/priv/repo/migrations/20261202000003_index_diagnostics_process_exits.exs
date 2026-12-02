defmodule Backplane.Repo.Migrations.IndexDiagnosticsProcessExits do
  use Ecto.Migration

  def change do
    create index(:diagnostics_events, [:source_id, "(body->'correlation'->>'process_instance')"],
             name: :diagnostics_events_host_process_exit_index,
             where: "event_type = 'process_exit' AND (body->'quality'->>'origin') = 'host'"
           )
  end
end
