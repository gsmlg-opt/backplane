defmodule Backplane.Repo.Migrations.CreateCanonicalAuthIdentities do
  use Ecto.Migration

  def up do
    create table(:auth_identities, primary_key: false) do
      add :id, :binary_id, primary_key: true, default: fragment("gen_random_uuid()")
      add :user_id, references(:auth_users, type: :binary_id, on_delete: :delete_all), null: false

      add :provider_id, references(:auth_providers, type: :binary_id, on_delete: :restrict),
        null: false

      add :issuer, :text, null: false
      add :subject, :text, null: false
      add :email, :text
      add :name, :text
      add :verification_source, :text
      add :seen_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:auth_identities, [:issuer, :subject])
    create index(:auth_identities, [:user_id])
    create index(:auth_identities, [:provider_id])

    create table(:auth_identity_mappings, primary_key: false) do
      add :legacy_user_id, references(:users, type: :binary_id, on_delete: :restrict),
        primary_key: true

      add :user_id, references(:auth_users, type: :binary_id, on_delete: :restrict), null: false
      add :source, :text, null: false
      add :version, :integer, null: false
      add :migrated_at, :utc_datetime_usec, null: false
    end

    create unique_index(:auth_identity_mappings, [:user_id])

    create table(:auth_identity_cutovers, primary_key: false) do
      add :id, :integer, primary_key: true
      add :completed_at, :utc_datetime_usec
    end

    create constraint(:auth_identity_cutovers, :auth_identity_cutovers_singleton, check: "id = 1")
    execute "INSERT INTO #{qualified("auth_identity_cutovers")} (id) VALUES (1)"

    execute """
    CREATE FUNCTION #{qualified("auth_reject_legacy_identity_write")}() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE cutover_at timestamp;
    BEGIN
      SELECT completed_at INTO STRICT cutover_at
      FROM #{qualified("auth_identity_cutovers")} WHERE id = 1 FOR SHARE;
      IF cutover_at IS NOT NULL THEN
        RAISE EXCEPTION 'Backplane legacy identity data is read-only after canonical cutover'
          USING ERRCODE = '25006';
      END IF;
      RETURN NULL;
    END;
    $$;
    """

    for table <- ~w(users user_identities) do
      execute """
      CREATE TRIGGER protect_legacy_identity_write
        BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON #{qualified(table)}
        FOR EACH STATEMENT EXECUTE FUNCTION #{qualified("auth_reject_legacy_identity_write")}()
      """
    end
  end

  def down do
    raise "Canonical identity expansion requires a forward fix after cutover"
  end

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{identifier |> to_string() |> String.replace("\"", "\"\"")}")
    end)
  end
end
