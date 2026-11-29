defmodule Backplane.Repo.Migrations.SeedBackplaneMarketplace do
  use Ecto.Migration

  def up do
    execute("""
    INSERT INTO plugin_marketplaces (id, slug, inserted_at, updated_at)
    VALUES (gen_random_uuid(), 'backplane', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
    ON CONFLICT (slug) DO NOTHING
    """)
  end

  # A pre-existing marketplace may already have pins and clients at this URL.
  def down, do: :ok
end
