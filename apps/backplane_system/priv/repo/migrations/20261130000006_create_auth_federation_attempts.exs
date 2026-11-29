defmodule Backplane.Repo.Migrations.CreateAuthFederationAttempts do
  use Ecto.Migration

  def change do
    create table(:auth_federation_attempts, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :provider_id, references(:auth_providers, type: :binary_id, on_delete: :delete_all),
        null: false

      add :provider_revision, :utc_datetime_usec, null: false
      add :state_digest, :binary, null: false
      add :continuation_digest, :binary
      add :browser_binding, :binary, null: false
      add :nonce, :text, null: false
      add :payload, :binary, null: false
      add :purpose, :text, null: false
      add :stage, :text, null: false
      add :user_id, references(:auth_users, type: :binary_id, on_delete: :delete_all)
      add :session_id, references(:auth_sessions, type: :binary_id, on_delete: :delete_all)
      add :expires_at, :utc_datetime_usec, null: false
    end

    create unique_index(:auth_federation_attempts, [:state_digest])
    create unique_index(:auth_federation_attempts, [:continuation_digest])
    create index(:auth_federation_attempts, [:expires_at])
  end
end
