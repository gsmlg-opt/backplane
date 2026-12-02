defmodule Backplane.Repo.Migrations.FreezeConsentPolicy do
  use Ecto.Migration

  def up do
    alter table(:auth_authorization_transactions) do
      add :displayed_policy, :binary
    end

    # An unchanged CIMD document renews only its fetch deadline.
    execute "DROP TRIGGER invalidate_grants ON #{qualified("oauth_clients")}"

    execute """
    CREATE TRIGGER invalidate_grants AFTER UPDATE ON #{qualified("oauth_clients")} FOR EACH ROW
    WHEN ((to_jsonb(OLD) - 'updated_at' - 'metadata_expires_at') IS DISTINCT FROM
          (to_jsonb(NEW) - 'updated_at' - 'metadata_expires_at'))
    EXECUTE FUNCTION #{qualified("backplane_invalidate_client_grants")}()
    """
  end

  def down do
    execute "DROP TRIGGER invalidate_grants ON #{qualified("oauth_clients")}"

    execute "CREATE TRIGGER invalidate_grants AFTER UPDATE ON #{qualified("oauth_clients")} FOR EACH ROW EXECUTE FUNCTION #{qualified("backplane_invalidate_client_grants")}()"

    alter table(:auth_authorization_transactions) do
      remove :displayed_policy
    end
  end

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{identifier |> to_string() |> String.replace("\"", "\"\"")}")
    end)
  end
end
