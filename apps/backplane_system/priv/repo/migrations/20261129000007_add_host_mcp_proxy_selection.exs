defmodule Backplane.Repo.Migrations.AddHostMcpProxySelection do
  use Ecto.Migration

  def change do
    alter table(:skill_hosts) do
      add :mcp_proxy_selection, {:array, :string}, null: false, default: []
    end
  end
end
