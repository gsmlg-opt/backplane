defmodule Backplane.Repo.Migrations.RecordPluginBuilds do
  use Ecto.Migration

  def change do
    create table(:plugin_builds, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :release_id, references(:plugin_releases, type: :uuid, on_delete: :delete_all),
        null: false

      add :base_release_id, references(:plugin_releases, type: :uuid, on_delete: :nilify_all)
      add :base_build_id, references(:plugin_builds, type: :uuid, on_delete: :nilify_all)
      add :fingerprint, :string, null: false
      add :provenance, :map, null: false
      add :original, :boolean, null: false, default: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:plugin_builds, [:release_id, :fingerprint])
    create unique_index(:plugin_builds, [:release_id], where: "original")
    create index(:plugin_builds, [:base_release_id])
    create index(:plugin_builds, [:base_build_id])

    create table(:plugin_build_inputs, primary_key: false) do
      add :build_id, references(:plugin_builds, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :path, :text, primary_key: true
      # These are immutable snapshots. Deleting a source must not erase build history.
      add :skill_id, :text
      add :revision, :text
      add :artifact_digest, :string
      add :kind, :string, null: false
      add :evidence, :string, null: false
    end

    create index(:plugin_build_inputs, [:skill_id, :revision, :build_id])

    create constraint(:plugin_build_inputs, :plugin_build_inputs_evidence,
             check: """
             (kind = 'pinned' AND skill_id IS NOT NULL AND revision IS NOT NULL AND artifact_digest IS NOT NULL) OR
             (kind IN ('bundled', 'unknown') AND skill_id IS NULL AND revision IS NULL AND artifact_digest IS NULL)
             """
           )
  end
end
