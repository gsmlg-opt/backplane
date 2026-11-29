defmodule Backplane.Repo.Migrations.AddHostMcpSelection do
  use Ecto.Migration

  def change do
    alter table(:skill_hosts) do
      add :mcp_selection, {:array, :string}
    end
  end
end
