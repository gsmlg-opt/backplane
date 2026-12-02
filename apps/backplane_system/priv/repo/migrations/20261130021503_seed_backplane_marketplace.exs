defmodule Backplane.Repo.Migrations.SeedBackplaneMarketplace do
  use Ecto.Migration

  def up do
    execute("""
    INSERT INTO #{qualified("plugin_marketplaces")} (id, slug, inserted_at, updated_at)
    VALUES (gen_random_uuid(), 'backplane', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
    ON CONFLICT (slug) DO NOTHING
    """)
  end

  # A pre-existing marketplace may already have pins and clients at this URL.
  def down, do: :ok

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{identifier |> to_string() |> String.replace("\"", "\"\"")}")
    end)
  end
end
