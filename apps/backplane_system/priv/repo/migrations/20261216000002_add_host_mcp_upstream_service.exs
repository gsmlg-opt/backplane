defmodule Backplane.Repo.Migrations.AddHostMcpUpstreamService do
  use Ecto.Migration

  def change do
    alter table(:mcp_upstreams) do
      add :host_service_id,
          references(:host_api_services, type: :binary_id, on_delete: :restrict)
    end

    create index(:mcp_upstreams, [:host_service_id])
  end
end
