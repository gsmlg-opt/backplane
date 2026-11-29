defmodule Backplane.Repo.Migrations.AddPluginSourceSelection do
  use Ecto.Migration

  def change do
    alter table(:plugin_sources) do
      add :catalog_commit, :text
      add :catalog_fingerprint, :text
      add :catalog_entries, {:array, :map}, null: false, default: []
      add :selected_plugins, {:array, :text}
    end
  end
end
