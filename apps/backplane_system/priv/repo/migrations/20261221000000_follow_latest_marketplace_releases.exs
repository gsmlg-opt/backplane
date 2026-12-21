defmodule Backplane.Repo.Migrations.FollowLatestMarketplaceReleases do
  use Ecto.Migration
  import Ecto.Query, only: [from: 2]

  def up do
    alter table(:plugin_marketplace_entries) do
      add :follow_latest, :boolean, null: false, default: false
    end

    create index(:plugin_releases, [:plugin_id, "inserted_at DESC", :id],
             name: :plugin_releases_latest_index
           )

    flush()

    entries =
      from entry in "plugin_marketplace_entries",
        join: market in "plugin_marketplaces",
        on: market.id == entry.marketplace_id,
        where: market.slug == "backplane"

    repo().update_all(entries, [set: [follow_latest: true]], prefix: prefix())
  end

  def down do
    drop index(:plugin_releases, [:plugin_id], name: :plugin_releases_latest_index)

    alter table(:plugin_marketplace_entries) do
      remove :follow_latest
    end
  end
end
