defmodule Backplane.Repo.Migrations.CreatePluginMarketplaces do
  use Ecto.Migration

  def change do
    create table(:plugin_marketplaces, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :slug, :text, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:plugin_marketplaces, [:slug])

    create table(:plugin_marketplace_entries, primary_key: false) do
      add :marketplace_id, references(:plugin_marketplaces, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :release_id, references(:plugin_releases, type: :uuid, on_delete: :restrict),
        primary_key: true
    end
  end
end
