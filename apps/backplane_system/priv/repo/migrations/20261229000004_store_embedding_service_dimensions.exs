defmodule Backplane.Repo.Migrations.StoreEmbeddingServiceDimensions do
  use Ecto.Migration

  def up do
    create table(:embedding_service_models, primary_key: false) do
      add :service_id, references(:llm_openai_services, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :provider_id, references(:llm_providers, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :model, :text, primary_key: true
      add :native_dimensions, :integer
      add :output_dimensions, :integer
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:embedding_service_models, :embedding_service_models_valid_dimensions,
             check:
               "native_dimensions BETWEEN 1 AND 16000 AND output_dimensions BETWEEN 1 AND 16000"
           )

    # Keep verified sizes for migrated aliases. No model is enabled or probed
    # by this migration, and a replacement service gets a different identity.
    execute """
    INSERT INTO #{qualified("embedding_service_models")}
      (service_id, provider_id, model, native_dimensions, output_dimensions, inserted_at, updated_at)
    SELECT DISTINCT ON (s.id, m.model)
      s.id, s.provider_id, m.model, m.native_dimensions, m.output_dimensions, now(), now()
    FROM #{qualified("embedding_models")} m
    JOIN #{qualified("embedding_providers")} p ON p.id = m.provider_id
    JOIN #{qualified("llm_openai_services")} s ON s.provider_id = p.llm_provider_id
    WHERE p.deleted_at IS NULL AND m.enabled AND s.kind = 'embeddings'
      AND (s.model_policy = 'passthrough' OR m.model = ANY(s.models))
      AND (m.native_dimensions IS NOT NULL OR m.output_dimensions IS NOT NULL)
    ORDER BY s.id, m.model, m.updated_at DESC, m.id
    """
  end

  def down, do: drop(table(:embedding_service_models))

  defp qualified(table), do: ~s("#{String.replace(prefix() || "public", "\"", "\"\"")}".#{table})
end
