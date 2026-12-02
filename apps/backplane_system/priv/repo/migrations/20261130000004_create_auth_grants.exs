defmodule Backplane.Repo.Migrations.CreateAuthGrants do
  use Ecto.Migration

  def change do
    create table(:auth_grants, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :user_id, references(:auth_users, type: :uuid, on_delete: :delete_all), null: false
      add :client_id, references(:oauth_clients, type: :uuid, on_delete: :delete_all), null: false
      add :resource, :text, null: false
      add :scopes, {:array, :text}, null: false
      add :revision, :bigint, default: 1, null: false
      add :revoked_at, :utc_datetime_usec
    end

    create unique_index(:auth_grants, [:user_id, :client_id, :resource])

    create table(:auth_token_snapshots, primary_key: false) do
      add :token_id, references(:oauth_tokens, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :grant_id, references(:auth_grants, type: :uuid, on_delete: :delete_all), null: false
      add :grant_revision, :bigint, null: false
      add :security_version, :bigint, null: false
      add :authorization_version, :bigint, null: false
    end

    create index(:auth_token_snapshots, [:grant_id])

    execute """
            CREATE FUNCTION #{qualified("backplane_invalidate_auth_role")}() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN
              IF TG_TABLE_NAME = 'auth_user_roles' THEN
                UPDATE #{qualified("auth_users")} SET authorization_version = authorization_version + 1 WHERE id = OLD.user_id;
              ELSE
                UPDATE #{qualified("auth_users")} SET authorization_version = authorization_version + 1 WHERE id IN
                  (SELECT user_id FROM #{qualified("auth_user_roles")} WHERE role_id = OLD.role_id);
              END IF;
              RETURN NULL;
            END $$
            """,
            "DROP FUNCTION #{qualified("backplane_invalidate_auth_role")}()"

    for table <- [:auth_user_roles, :auth_role_scopes] do
      execute "CREATE TRIGGER invalidate_auth_role AFTER UPDATE OR DELETE ON #{qualified(table)} FOR EACH ROW EXECUTE FUNCTION #{qualified("backplane_invalidate_auth_role")}()",
              "DROP TRIGGER invalidate_auth_role ON #{qualified(table)}"
    end

    execute """
            CREATE FUNCTION #{qualified("backplane_invalidate_client_grants")}() RETURNS trigger LANGUAGE plpgsql AS $$
            DECLARE client_uuid uuid;
            BEGIN
              IF TG_TABLE_NAME = 'oauth_clients' THEN client_uuid := OLD.id;
              ELSE client_uuid := OLD.client_id; END IF;
              UPDATE #{qualified("auth_grants")} SET revision = revision + 1, revoked_at = now() WHERE client_id = client_uuid AND revoked_at IS NULL;
              RETURN NULL;
            END $$
            """,
            "DROP FUNCTION #{qualified("backplane_invalidate_client_grants")}()"

    execute "CREATE TRIGGER invalidate_grants AFTER UPDATE ON #{qualified("oauth_clients")} FOR EACH ROW EXECUTE FUNCTION #{qualified("backplane_invalidate_client_grants")}()",
            "DROP TRIGGER invalidate_grants ON #{qualified("oauth_clients")}"

    execute "CREATE TRIGGER invalidate_grants AFTER UPDATE OR DELETE ON #{qualified("oauth_clients_scopes")} FOR EACH ROW EXECUTE FUNCTION #{qualified("backplane_invalidate_client_grants")}()",
            "DROP TRIGGER invalidate_grants ON #{qualified("oauth_clients_scopes")}"
  end

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{identifier |> to_string() |> String.replace("\"", "\"\"")}")
    end)
  end
end
