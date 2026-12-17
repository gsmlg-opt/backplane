defmodule Backplane.Repo.Migrations.SupportMemoryEmbeddingDimensions do
  use Ecto.Migration

  def up do
    alter table(:embedding_models) do
      add :native_dimensions, :integer
      add :output_dimensions, :integer
    end

    create constraint(:embedding_models, :embedding_models_valid_dimensions,
             check:
               "native_dimensions BETWEEN 1 AND 16000 AND output_dimensions BETWEEN 1 AND 16000"
           )

    # The old column recorded neither the provider nor the model. Keep its data,
    # but leave the key unknown until the worker replaces the vector.
    execute """
    ALTER TABLE #{records()}
      ALTER COLUMN embedding TYPE vector,
      ADD COLUMN embedding_key text
    """
  end

  def down do
    # pgvector rejects this cast if any size differs. Roll back the migration
    # atomically instead of silently dropping or truncating those vectors.
    execute """
    ALTER TABLE #{records()}
      ALTER COLUMN embedding TYPE vector(2560) USING embedding::vector(2560),
      DROP COLUMN embedding_key
    """

    alter table(:embedding_models) do
      remove :output_dimensions
      remove :native_dimensions
    end
  end

  defp records, do: ~s("#{String.replace(prefix() || "public", "\"", "\"\"")}".memory_records)
end
