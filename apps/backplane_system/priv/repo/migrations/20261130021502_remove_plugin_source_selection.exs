defmodule Backplane.Repo.Migrations.RemovePluginSourceSelection do
  use Ecto.Migration

  def change do
    alter table(:plugin_sources) do
      remove :selected_plugins, {:array, :text}
      remove :catalog_entries, {:array, :map}, null: false, default: []
      remove :catalog_fingerprint, :text
      remove :catalog_commit, :text
    end
  end
end
