defmodule Backplane.Repo.Migrations.ScopeAgentMcpServersToHosts do
  use Ecto.Migration

  def up do
    alter table(:agent_mcp_servers) do
      add :global, :boolean, null: false, default: false
    end

    create unique_index(:agent_mcp_servers, [:id, :prefix])

    create table(:agent_mcp_server_hosts, primary_key: false) do
      add :prefix, :string, null: false

      add :server_id,
          references(:agent_mcp_servers,
            type: :binary_id,
            with: [prefix: :prefix],
            on_delete: :delete_all
          ),
          primary_key: true

      add :host_id, references(:skill_hosts, type: :binary_id, on_delete: :delete_all),
        primary_key: true
    end

    create unique_index(:agent_mcp_server_hosts, [:host_id, :prefix])

    servers = qualified("agent_mcp_servers")
    hosts = qualified("agent_mcp_server_hosts")
    execute "UPDATE #{servers} SET global = true WHERE host_id IS NULL"

    execute """
    INSERT INTO #{hosts} (server_id, prefix, host_id)
    SELECT id, prefix, host_id FROM #{servers} WHERE host_id IS NOT NULL
    """

    alter table(:agent_mcp_servers) do
      remove :host_id
    end
  end

  def down do
    servers = qualified("agent_mcp_servers")
    hosts = qualified("agent_mcp_server_hosts")

    # Never broaden a restricted server when the old schema cannot represent its scope.
    execute """
    DO $$ BEGIN
      IF EXISTS (
        SELECT 1 FROM #{servers} s
        WHERE NOT s.global AND (SELECT count(*) FROM #{hosts} h WHERE h.server_id = s.id) <> 1
      ) THEN
        RAISE EXCEPTION 'Assign exactly one host to each restricted MCP server before rollback';
      END IF;
    END $$
    """

    alter table(:agent_mcp_servers) do
      add :host_id, references(:skill_hosts, type: :binary_id, on_delete: :delete_all)
    end

    execute """
    UPDATE #{servers} s SET host_id = h.host_id
    FROM #{hosts} h WHERE s.id = h.server_id
    """

    create unique_index(:agent_mcp_servers, [:host_id, :prefix],
             name: :agent_mcp_servers_host_id_prefix_idx
           )

    create index(:agent_mcp_servers, [:host_id])
    drop table(:agent_mcp_server_hosts)
    drop index(:agent_mcp_servers, [:id, :prefix])

    alter table(:agent_mcp_servers) do
      remove :global
    end
  end

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{String.replace(identifier, "\"", "\"\"")}")
    end)
  end
end
