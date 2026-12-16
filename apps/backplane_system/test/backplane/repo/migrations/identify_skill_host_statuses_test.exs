defmodule Backplane.Repo.Migrations.IdentifySkillHostStatusesTestRepo do
  use Ecto.Repo, otp_app: :backplane_system, adapter: Ecto.Adapters.Postgres
end

defmodule Backplane.Repo.Migrations.IdentifySkillHostStatusesTest do
  use ExUnit.Case, async: false

  alias Backplane.Repo.Migrations.IdentifySkillHostStatuses
  alias Backplane.Repo.Migrations.IdentifySkillHostStatusesTestRepo, as: Repo

  @version 20_261_216_000_001

  setup do
    path = Application.app_dir(:backplane_system, "priv/repo/migrations")
    Code.require_file("20261216000001_identify_skill_host_statuses.exs", path)
    config = Backplane.Repo.config() |> Keyword.delete(:pool) |> Keyword.put(:pool_size, 2)
    start_supervised!({Repo, config})
    prefix = "skill_status_#{System.unique_integer([:positive])}"
    Repo.query!(~s|CREATE SCHEMA "#{prefix}"|)
    table = ~s|"#{prefix}".skill_host_statuses|

    Repo.query!("""
    CREATE TABLE #{table} (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(), host_id uuid NOT NULL,
      skill_id text, skill_slug text, skill_name text NOT NULL,
      status text NOT NULL DEFAULT 'installed',
      inserted_at timestamp NOT NULL DEFAULT now(), updated_at timestamp NOT NULL DEFAULT now()
    )
    """)

    Repo.query!("""
    CREATE UNIQUE INDEX skill_host_statuses_host_id_skill_name_index
    ON #{table} (host_id, skill_name)
    """)

    on_exit(fn ->
      {:ok, pid} = Repo.start_link(config)

      try do
        Repo.query!(~s|DROP SCHEMA "#{prefix}" CASCADE|)
      after
        GenServer.stop(pid)
      end
    end)

    {:ok, table: table, opts: [prefix: prefix, log: false], prefix: prefix}
  end

  test "preserves records, backfills identities and guards a prefixed rollback", context do
    %{table: table, opts: opts} = context
    host = Ecto.UUID.generate()

    Repo.query!("""
    INSERT INTO #{table} (host_id, skill_id, skill_slug, skill_name)
    VALUES ('#{host}', 'one', 'slug-one', 'First'),
           ('#{host}', NULL, 'slug-two', 'Second'),
           ('#{host}', NULL, NULL, 'Legacy')
    """)

    rows = Repo.query!("SELECT * FROM #{table} ORDER BY skill_name").rows
    assert :ok = Ecto.Migrator.up(Repo, @version, IdentifySkillHostStatuses, opts)

    assert [["First", "id:one"], ["Legacy", "name:Legacy"], ["Second", "slug:slug-two"]] =
             Repo.query!("SELECT skill_name, skill_key FROM #{table} ORDER BY skill_name").rows

    Repo.query!("""
    INSERT INTO #{table} (host_id, skill_id, skill_name, skill_key)
    VALUES ('#{host}', 'another', 'First', 'id:another')
    """)

    assert_raise Postgrex.Error, ~r/Resolve same-name skill statuses/, fn ->
      Ecto.Migrator.down(Repo, @version, IdentifySkillHostStatuses, opts)
    end

    assert [[4]] = Repo.query!("SELECT count(*) FROM #{table}").rows
    Repo.query!("DELETE FROM #{table} WHERE skill_id = 'another'")
    assert :ok = Ecto.Migrator.down(Repo, @version, IdentifySkillHostStatuses, opts)
    assert Repo.query!("SELECT * FROM #{table} ORDER BY skill_name").rows == rows
  end

  test "retains renamed history and directs reports to the newest row", context do
    %{table: table, opts: opts} = context
    host = Ecto.UUID.generate()

    Repo.query!("""
    INSERT INTO #{table} (host_id, skill_id, skill_name, updated_at)
    VALUES ('#{host}', 'one', 'Old name', '2026-01-01'),
           ('#{host}', 'one', 'New name', '2026-02-01')
    """)

    rows = Repo.query!("SELECT * FROM #{table} ORDER BY skill_name").rows
    assert :ok = Ecto.Migrator.up(Repo, @version, IdentifySkillHostStatuses, opts)

    assert [["New name", "id:one"], ["Old name", "historical:" <> _]] =
             Repo.query!("SELECT skill_name, skill_key FROM #{table} ORDER BY skill_name").rows

    assert [[2]] = Repo.query!("SELECT count(*) FROM #{table}").rows
    assert :ok = Ecto.Migrator.down(Repo, @version, IdentifySkillHostStatuses, opts)
    assert Repo.query!("SELECT * FROM #{table} ORDER BY skill_name").rows == rows
  end
end
