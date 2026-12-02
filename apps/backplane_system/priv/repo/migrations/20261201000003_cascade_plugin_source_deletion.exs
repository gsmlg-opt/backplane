defmodule Backplane.Repo.Migrations.CascadePluginSourceDeletion do
  use Ecto.Migration

  def change do
    for {table, column, target, previous} <- [
          {:plugins, :source_id, :plugin_sources, :nilify_all},
          {:plugin_releases, :plugin_id, :plugins, :restrict},
          {:plugin_channels, :plugin_id, :plugins, :restrict},
          {:plugin_channels, :release_id, :plugin_releases, :restrict},
          {:plugin_installations, :plugin_id, :plugins, :restrict},
          {:plugin_installations, :desired_release_id, :plugin_releases, :restrict},
          {:plugin_installations, :actual_release_id, :plugin_releases, :restrict},
          {:plugin_marketplace_entries, :release_id, :plugin_releases, :restrict}
        ] do
      alter table(table) do
        modify column, references(target, type: :uuid, on_delete: :delete_all),
          from: references(target, type: :uuid, on_delete: previous)
      end
    end

    execute(
      """
      UPDATE #{qualified("plugins")} p SET enabled = FALSE, updated_at = CURRENT_TIMESTAMP AT TIME ZONE 'UTC'
      FROM #{qualified("plugin_sources")} s
      WHERE p.source_id = s.id AND NOT s.enabled AND p.enabled
      """,
      "SELECT 1"
    )
  end

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{identifier |> to_string() |> String.replace("\"", "\"\"")}")
    end)
  end
end
