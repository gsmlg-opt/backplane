defmodule Backplane.Repo.Migrations.CreateSkillBlobGcMarks do
  use Ecto.Migration

  def change do
    create table(:skill_blob_gc_marks, primary_key: false) do
      add :blob_ref, :text, primary_key: true
      add :store, :text, primary_key: true

      add :unreferenced_at, :utc_datetime_usec,
        null: false,
        default: fragment("clock_timestamp()")
    end

    create index(:skills, [:archive_ref], where: "archive_ref IS NOT NULL")
  end
end
