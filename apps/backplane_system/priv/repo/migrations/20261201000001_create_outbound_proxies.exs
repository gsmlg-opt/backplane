defmodule Backplane.Repo.Migrations.CreateOutboundProxies do
  use Ecto.Migration

  @upstreams [:llm_providers, :mcp_upstreams, :skill_sources, :plugin_sources]

  def change do
    create table(:outbound_proxies, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :url, :text, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:outbound_proxies, [:name])

    for upstream <- @upstreams do
      alter table(upstream) do
        add :outbound_proxy_id,
            references(:outbound_proxies, type: :binary_id, on_delete: :restrict)
      end

      create index(upstream, [:outbound_proxy_id])
    end
  end
end
