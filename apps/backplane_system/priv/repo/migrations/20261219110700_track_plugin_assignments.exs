defmodule Backplane.Repo.Migrations.TrackPluginAssignments do
  use Ecto.Migration

  def change do
    # The existing installation UUID is the assignment instance, including on upgrades.
    alter table(:plugin_installations) do
      add :generation, :bigint, null: false, default: 1
      add :reported_generation, :bigint
      add :confirmed_generation, :bigint
    end

    # Deliberately no foreign keys. Deleting a source must not delete pending work.
    create table(:plugin_revocations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :target, :text, null: false
      add :plugin_id, :uuid, null: false
      add :generation, :bigint, null: false
      add :status, :text, null: false, default: "pending"
      timestamps(type: :utc_datetime_usec)
    end

    create index(:plugin_revocations, [:target, :status, :id])
    create index(:plugin_revocations, [:updated_at])
  end
end
