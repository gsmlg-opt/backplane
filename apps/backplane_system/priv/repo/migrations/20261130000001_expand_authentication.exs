defmodule Backplane.Repo.Migrations.ExpandAuthentication do
  use Ecto.Migration

  def change do
    alter table(:auth_users) do
      add :email_verified_at, :utc_datetime_usec
      add :security_version, :bigint, null: false, default: 1
      add :authorization_version, :bigint, null: false, default: 1
    end

    alter table(:auth_sessions) do
      add :primary_authenticated_at, :utc_datetime_usec
      add :authenticated_at, :utc_datetime_usec
      add :last_seen_at, :utc_datetime_usec
      add :mfa_verified_at, :utc_datetime_usec
      add :amr, {:array, :string}, default: [], null: false
      add :security_version, :bigint
    end

    create table(:auth_authorization_transactions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :digest, :binary, null: false
      add :binding, :binary, null: false
      add :params, :map, null: false
      add :user_id, references(:auth_users, type: :uuid, on_delete: :delete_all)
      add :session_id, references(:auth_sessions, type: :uuid, on_delete: :delete_all)
      add :effective_scope, :text
      add :expires_at, :utc_datetime_usec, null: false
    end

    create unique_index(:auth_authorization_transactions, [:digest])
    create index(:auth_authorization_transactions, [:expires_at])

    create table(:auth_login_transactions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :digest, :binary, null: false
      add :binding, :binary, null: false

      add :authorization_id,
          references(:auth_authorization_transactions, type: :uuid, on_delete: :delete_all)

      add :user_id, references(:auth_users, type: :uuid, on_delete: :delete_all)
      add :session_id, references(:auth_sessions, type: :uuid, on_delete: :delete_all)
      add :return_to, :text
      add :security_version, :bigint
      add :stage, :string, null: false
      add :primary_authenticated_at, :utc_datetime_usec
      add :primary_method, :string
      add :expires_at, :utc_datetime_usec, null: false
      add :attempts, :integer, null: false, default: 0
    end

    create unique_index(:auth_login_transactions, [:digest])
    create index(:auth_login_transactions, [:expires_at])

    create table(:auth_totp_factors, primary_key: false) do
      add :user_id, references(:auth_users, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :secret, :binary, null: false
      add :confirmed_at, :utc_datetime_usec
      add :last_step, :bigint
      add :expires_at, :utc_datetime_usec
    end

    create table(:auth_recovery_codes, primary_key: false) do
      add :user_id,
          references(:auth_totp_factors, column: :user_id, type: :uuid, on_delete: :delete_all),
          null: false

      add :digest, :binary, null: false
      add :used_at, :utc_datetime_usec
    end

    create unique_index(:auth_recovery_codes, [:user_id, :digest])
  end
end
