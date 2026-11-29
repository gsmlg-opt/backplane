defmodule Backplane.Repo.Migrations.AddAuthChallenges do
  use Ecto.Migration

  def change do
    alter table(:auth_totp_factors) do
      add :enrollment_id, :uuid
    end

    create table(:auth_challenges, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :purpose, :string, null: false
      add :user_id, references(:auth_users, type: :uuid, on_delete: :delete_all)
      add :subject, :text
      add :email, :text, null: false
      add :security_version, :bigint
      add :digest, :binary, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :used_at, :utc_datetime_usec
      add :encrypted_message, :binary
      add :sent_at, :utc_datetime_usec
    end

    create unique_index(:auth_challenges, [:digest])
    create index(:auth_challenges, [:expires_at])

    create table(:auth_rate_windows, primary_key: false) do
      add :bucket, :binary, primary_key: true
      add :starts_at, :bigint, primary_key: true
      add :requests, :integer, null: false
    end
  end
end
