defmodule Backplane.Repo.Migrations.AddPluginEnabled do
  use Ecto.Migration

  def change do
    alter table(:plugins) do
      add :enabled, :boolean, null: false, default: true
    end
  end
end
