defmodule Backplane.Repo.Migrations.RetireAdminOidcClient do
  use Ecto.Migration

  def up do
    execute """
    UPDATE #{qualified("oauth_clients")}
    SET metadata = (metadata - 'trusted_first_party') || '{"disabled": true}'::jsonb,
        updated_at = timezone('UTC', now())
    WHERE id = 'ba000000-0000-4000-8000-000000000001'
      AND metadata->>'backplane_builtin' = 'admin'
    """
  end

  # A rollback must not re-enable a retired credential.
  def down, do: :ok

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{identifier |> to_string() |> String.replace("\"", "\"\"")}")
    end)
  end
end
