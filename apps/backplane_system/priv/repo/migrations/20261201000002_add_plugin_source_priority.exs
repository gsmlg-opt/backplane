defmodule Backplane.Repo.Migrations.AddPluginSourcePriority do
  use Ecto.Migration

  def change do
    alter table(:plugin_sources) do
      add :priority, :integer, null: false, default: 100
    end

    create constraint(:plugin_sources, :plugin_source_priority_nonnegative,
             check: "priority >= 0"
           )
  end
end
