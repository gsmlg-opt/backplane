defmodule Backplane.Repo.Migrations.AddHostServiceBaseUrl do
  use Ecto.Migration

  def change do
    alter table(:host_api_services) do
      add :base_url, :text
    end
  end
end
