defmodule Backplane.Repo.Migrations.AddAdminAuth do
  use Ecto.Migration

  def change do
    create table(:auth_admin_sessions, primary_key: false) do
      add :digest, :binary, primary_key: true
      add :user_id, references(:auth_users, type: :uuid, on_delete: :delete_all), null: false
      add :security_version, :bigint, null: false
      add :authenticated_at, :utc_datetime_usec, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :last_seen_at, :utc_datetime_usec, null: false
    end

    create table(:auth_admin_bootstrap, primary_key: false) do
      add :id, :integer, primary_key: true
      add :user_id, references(:auth_users, type: :uuid, on_delete: :restrict), null: false
      add :status, :string, null: false
    end

    create constraint(:auth_admin_bootstrap, :singleton_candidate,
             check: "id = 1 AND status IN ('pending','completed')"
           )
  end
end
