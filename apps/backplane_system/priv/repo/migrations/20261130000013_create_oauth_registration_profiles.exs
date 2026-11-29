defmodule Backplane.Repo.Migrations.CreateOauthRegistrationProfiles do
  use Ecto.Migration

  def change do
    create table(:oauth_registration_profiles, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :string, size: 128, null: false
      add :enabled, :boolean, default: true, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:oauth_registration_profiles, [:name])
  end
end
