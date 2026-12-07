defmodule Backplane.Repo.Migrations.CreateImageOperationsAndAssets do
  use Ecto.Migration

  def change do
    create table(:image_operations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :owner, :binary, null: false
      add :idempotency_key, :text, null: false
      add :fingerprint, :binary, null: false
      add :authorization, :map, null: false
      add :payload, :binary
      add :action, :string, null: false
      add :route, :map, null: false
      add :input_ids, {:array, :uuid}, null: false, default: []
      add :relations, :map, null: false
      add :output_id, :uuid, null: false
      add :status, :string, null: false, default: "queued"
      add :submission_state, :string, null: false, default: "not_attempted"
      add :cancel_requested_at, :utc_datetime_usec
      add :lease_until, :utc_datetime_usec
      add :request_id, :text
      add :usage, :map
      add :error_code, :string
      add :expires_at, :utc_datetime_usec, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:image_operations, [:owner, :idempotency_key])
    create index(:image_operations, [:status, :inserted_at])
    create index(:image_operations, [:input_ids], using: :gin)
    create index(:image_operations, [:expires_at])

    create table(:image_assets, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :owner, :binary, null: false
      add :source, :string, null: false
      add :operation_id, references(:image_operations, type: :uuid, on_delete: :nilify_all)
      add :descriptor, :map, null: false
      add :route, :map
      add :expires_at, :utc_datetime_usec, null: false
      add :purged_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create index(:image_assets, [:expires_at], where: "purged_at IS NULL")
  end
end
