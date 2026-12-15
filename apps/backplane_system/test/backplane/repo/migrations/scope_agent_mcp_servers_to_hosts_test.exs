defmodule Backplane.Repo.Migrations.ScopeAgentMcpServersToHostsTestRepo do
  use Ecto.Repo, otp_app: :backplane_system, adapter: Ecto.Adapters.Postgres
end

defmodule Backplane.Repo.Migrations.ScopeAgentMcpServersToHostsTest do
  use ExUnit.Case, async: false

  alias Backplane.Repo.Migrations.{CreateAgentMcpServers, ScopeAgentMcpServersToHosts}
  alias Backplane.Repo.Migrations.ScopeAgentMcpServersToHostsTestRepo, as: Repo

  @version 20_261_215_000_001

  test "preserves global and restricted servers across a prefixed upgrade and rollback" do
    path = Application.app_dir(:backplane_system, "priv/repo/migrations")
    Code.require_file("20260529000001_create_agent_mcp_servers.exs", path)
    Code.require_file("20261215000001_scope_agent_mcp_servers_to_hosts.exs", path)

    config = Backplane.Repo.config() |> Keyword.delete(:pool) |> Keyword.put(:pool_size, 2)
    start_supervised!({Repo, config})
    prefix = "agent_mcp_#{System.unique_integer([:positive])}"
    opts = [prefix: prefix, log: false]
    servers = ~s|"#{prefix}".agent_mcp_servers|
    Repo.query!(~s|CREATE SCHEMA "#{prefix}"|)

    try do
      Repo.query!(~s|CREATE TABLE "#{prefix}".skill_hosts (id uuid PRIMARY KEY)|)
      Repo.query!(~s|INSERT INTO "#{prefix}".skill_hosts VALUES (gen_random_uuid())|)
      assert :ok = Ecto.Migrator.up(Repo, 20_260_529_000_001, CreateAgentMcpServers, opts)

      Repo.query!("""
      INSERT INTO #{servers} (id, name, prefix, host_id, inserted_at, updated_at)
      VALUES (gen_random_uuid(), 'Global', 'all', NULL, now(), now()),
             (gen_random_uuid(), 'Restricted', 'one', (SELECT id FROM "#{prefix}".skill_hosts), now(), now())
      """)

      original = "SELECT id, prefix, host_id FROM #{servers} ORDER BY prefix"
      rows = Repo.query!(original).rows
      [[global_id, "all", nil], [server_id, "one", host_id]] = rows
      assert :ok = Ecto.Migrator.up(Repo, @version, ScopeAgentMcpServersToHosts, opts)

      assert [[^global_id, "all", true, nil], [^server_id, "one", false, ^host_id]] =
               Repo.query!("""
               SELECT s.id, s.prefix, s.global, h.host_id
               FROM #{servers} s
               LEFT JOIN "#{prefix}".agent_mcp_server_hosts h
                 ON h.server_id = s.id AND h.prefix = s.prefix
               ORDER BY s.prefix
               """).rows

      Repo.query!("UPDATE #{servers} SET global = false WHERE prefix = 'all'")

      assert_raise Postgrex.Error, ~r/Assign exactly one host/, fn ->
        Ecto.Migrator.down(Repo, @version, ScopeAgentMcpServersToHosts, opts)
      end

      Repo.query!("UPDATE #{servers} SET global = true WHERE prefix = 'all'")
      assert :ok = Ecto.Migrator.down(Repo, @version, ScopeAgentMcpServersToHosts, opts)
      assert Repo.query!(original).rows == rows
    after
      Repo.query!(~s|DROP SCHEMA "#{prefix}" CASCADE|)
    end
  end
end
