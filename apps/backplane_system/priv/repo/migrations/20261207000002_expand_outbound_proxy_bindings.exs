defmodule Backplane.Repo.Migrations.ExpandOutboundProxyBindings do
  use Ecto.Migration

  def change do
    for resource <- [:credentials, :embedding_providers, :auth_providers] do
      alter table(resource) do
        add :outbound_proxy_id,
            references(:outbound_proxies, type: :binary_id, on_delete: :restrict)
      end

      create index(resource, [:outbound_proxy_id])
    end

    create table(:outbound_proxy_bindings, primary_key: false) do
      add :key, :string, primary_key: true

      add :outbound_proxy_id,
          references(:outbound_proxies, type: :binary_id, on_delete: :restrict), null: false
    end

    create index(:outbound_proxy_bindings, [:outbound_proxy_id])
  end
end
