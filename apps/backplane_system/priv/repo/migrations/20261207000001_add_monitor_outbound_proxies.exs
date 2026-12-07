defmodule Backplane.Repo.Migrations.AddMonitorOutboundProxies do
  use Ecto.Migration

  def change do
    for resource <- [:monitor_api_accounts, :monitor_plans] do
      alter table(resource) do
        add :outbound_proxy_id,
            references(:outbound_proxies, type: :binary_id, on_delete: :restrict)
      end

      create index(resource, [:outbound_proxy_id])
    end
  end
end
