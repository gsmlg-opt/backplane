defmodule Backplane.Repo.Migrations.ScopeModelCatalogEntries do
  use Ecto.Migration

  def up do
    alter table(:llm_codex_catalog_entries) do
      add(:catalog, :text, null: false, default: "codex")
      modify(:enabled, :boolean, null: false, default: true)
    end

    create constraint(:llm_codex_catalog_entries, :llm_model_catalog_client,
             check: "catalog IN ('codex', 'sigma', 'synapsis')"
           )

    create unique_index(:llm_codex_catalog_entries, [:catalog, :public_model_id])
    drop unique_index(:llm_codex_catalog_entries, [:public_model_id])
  end

  def down do
    # Do not reclassify other clients' models as Codex entries on rollback.
    execute("""
    DO $$ BEGIN
      IF EXISTS (SELECT FROM llm_codex_catalog_entries WHERE catalog <> 'codex') THEN
        RAISE EXCEPTION 'Export and remove Sigma and Synapsis catalog entries before rollback';
      END IF;
    END $$;
    """)

    create unique_index(:llm_codex_catalog_entries, [:public_model_id])
    drop unique_index(:llm_codex_catalog_entries, [:catalog, :public_model_id])
    drop constraint(:llm_codex_catalog_entries, :llm_model_catalog_client)

    alter table(:llm_codex_catalog_entries) do
      remove(:catalog)
      modify(:enabled, :boolean, null: false, default: false)
    end
  end
end
