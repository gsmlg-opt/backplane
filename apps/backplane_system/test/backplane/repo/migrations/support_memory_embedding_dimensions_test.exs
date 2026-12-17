defmodule Backplane.Repo.Migrations.EmbeddingDimensionsTestRepo do
  use Ecto.Repo, otp_app: :backplane_system, adapter: Ecto.Adapters.Postgres
end

defmodule Backplane.Repo.Migrations.SupportMemoryEmbeddingDimensionsTest do
  use ExUnit.Case, async: false

  alias Backplane.Repo.Migrations.EmbeddingDimensionsTestRepo, as: Repo
  alias Backplane.Repo.Migrations.SupportMemoryEmbeddingDimensions, as: Migration

  @version 20_261_217_000_001

  test "preserves unlabelled legacy vectors and refuses a lossy rollback" do
    path = Application.app_dir(:backplane_system, "priv/repo/migrations")
    Code.require_file("20261217000001_support_memory_embedding_dimensions.exs", path)
    config = Backplane.Repo.config() |> Keyword.delete(:pool) |> Keyword.put(:pool_size, 2)
    start_supervised!({Repo, config})
    prefix = "embedding_dimensions_#{System.unique_integer([:positive])}"
    opts = [prefix: prefix, log: false]
    Repo.query!("CREATE SCHEMA #{prefix}")

    try do
      records = "#{prefix}.memory_records"
      models = "#{prefix}.embedding_models"
      Repo.query!("CREATE TABLE #{records} (id integer PRIMARY KEY, embedding vector(2560))")
      Repo.query!("CREATE TABLE #{models} (id integer PRIMARY KEY)")

      Repo.query!(
        "INSERT INTO #{records} VALUES (1, array_fill(0.25::real, ARRAY[2560])::vector), (2, NULL)"
      )

      before = Repo.query!("SELECT id, embedding::text FROM #{records} ORDER BY id").rows

      assert :ok = Ecto.Migrator.up(Repo, @version, Migration, opts)
      assert Repo.query!("SELECT id, embedding::text FROM #{records} ORDER BY id").rows == before

      assert [[nil, 2560], [nil, nil]] =
               Repo.query!(
                 "SELECT embedding_key, vector_dims(embedding) FROM #{records} ORDER BY id"
               ).rows

      Repo.query!("INSERT INTO #{models} (id, native_dimensions) VALUES (1, 768)")

      for size <- [0, -1, 16_001] do
        assert_raise Postgrex.Error, ~r/embedding_models_valid_dimensions/, fn ->
          Repo.query!("UPDATE #{models} SET output_dimensions = $1", [size])
        end
      end

      Repo.query!(
        "INSERT INTO #{records} VALUES (3, array_fill(1::real, ARRAY[768])::vector, 'new-model')"
      )

      assert_raise Postgrex.Error, ~r/expected 2560 dimensions/, fn ->
        Ecto.Migrator.down(Repo, @version, Migration, opts)
      end

      assert [["new-model", 768]] =
               Repo.query!(
                 "SELECT embedding_key, vector_dims(embedding) FROM #{records} WHERE id = 3"
               ).rows

      Repo.query!("DELETE FROM #{records} WHERE id = 3")
      assert :ok = Ecto.Migrator.down(Repo, @version, Migration, opts)
      assert Repo.query!("SELECT id, embedding::text FROM #{records} ORDER BY id").rows == before
    after
      Repo.query!("DROP SCHEMA #{prefix} CASCADE")
    end
  end
end
