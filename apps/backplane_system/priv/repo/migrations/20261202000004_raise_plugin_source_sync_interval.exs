defmodule Backplane.Repo.Migrations.RaisePluginSourceSyncInterval do
  use Ecto.Migration

  def up do
    execute "UPDATE #{qualified("plugin_sources")} SET interval_seconds = 3600 WHERE interval_seconds < 3600"

    alter table(:plugin_sources) do
      modify :interval_seconds, :integer, null: false, default: 3600
    end

    create constraint(:plugin_sources, :plugin_source_interval_at_least_one_hour,
             check: "interval_seconds >= 3600"
           )
  end

  def down do
    drop constraint(:plugin_sources, :plugin_source_interval_at_least_one_hour)

    alter table(:plugin_sources) do
      modify :interval_seconds, :integer, null: false, default: 300
    end
  end

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{identifier |> to_string() |> String.replace("\"", "\"\"")}")
    end)
  end
end
