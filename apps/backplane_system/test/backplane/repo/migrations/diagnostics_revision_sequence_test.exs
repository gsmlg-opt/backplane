defmodule Backplane.Repo.Migrations.DiagnosticsRevisionSequenceTest do
  use ExUnit.Case, async: false

  defmodule TestRepo do
    use Ecto.Repo, otp_app: :backplane_system, adapter: Ecto.Adapters.Postgres
  end

  @projections 20_261_129_000_001
  @repair 20_261_202_000_001
  @path Application.app_dir(:backplane_system, "priv/repo/migrations")
  @name "diagnostics_issue_change_revisions"

  setup do
    config = Application.fetch_env!(:backplane_system, Backplane.Repo) |> Keyword.delete(:pool)
    start_supervised!({TestRepo, config})
    schemas = for i <- 1..2, do: "diag_sequence_#{System.unique_integer([:positive])}_#{i}"
    Enum.each(schemas, &TestRepo.query!("CREATE SCHEMA #{&1}"))

    on_exit(fn ->
      {:ok, pid} = TestRepo.start_link(config)

      try do
        Enum.each(schemas, &TestRepo.query!("DROP SCHEMA #{&1} CASCADE"))
      after
        GenServer.stop(pid)
      end
    end)

    %{schemas: schemas, config: config}
  end

  test "default, prefixed and rolled-back installations allocate independent revisions", %{
    schemas: [one, two],
    config: config
  } do
    public = sequence("public")

    for schema <- [one, two] do
      # Leave public first on the search path during the diagnostics migration.
      assert @projections in Ecto.Migrator.run(TestRepo, @path, :up,
               prefix: schema,
               to: @projections,
               log: false
             )

      assert next_default(schema) == 1
    end

    assert next_default(one) == 2
    assert sequence("public") == public

    assert Ecto.Migrator.run(TestRepo, @path, :down, prefix: one, step: 1, log: false) == [
             @projections
           ]

    assert [[nil]] == TestRepo.query!("SELECT to_regclass($1)::text", [one <> "." <> @name]).rows
    assert next_default(two) == 2
    assert sequence("public") == public

    # Later authentication and marketplace migrations contain unqualified SQL.
    # Run each complete install on its own schema's connection search path.
    for schema <- [one, two] do
      stop_supervised(TestRepo)

      start_supervised!(
        {TestRepo, Keyword.put(config, :parameters, search_path: schema <> ",public")}
      )

      assert @repair in Ecto.Migrator.run(TestRepo, @path, :up,
               prefix: schema,
               all: true,
               log: false
             )
    end

    assert next_default(one) == 1
    assert next_default(two) == 3
    assert sequence("public") == public
  end

  test "repair detaches a legacy cross-schema default and preserves the old high water mark", %{
    schemas: [target, legacy]
  } do
    TestRepo.query!("CREATE SEQUENCE #{legacy}.#{@name} START 700")

    TestRepo.query!(
      "CREATE TABLE #{target}.diagnostics_issue_changes (revision bigint DEFAULT nextval('#{legacy}.#{@name}'))"
    )

    TestRepo.query!("INSERT INTO #{target}.diagnostics_issue_changes DEFAULT VALUES")
    [migration] = Path.wildcard(Path.join(@path, "#{@repair}_*"))
    Code.require_file(migration)

    assert :ok =
             Ecto.Migrator.up(
               TestRepo,
               @repair,
               Backplane.Repo.Migrations.LocalizeDiagnosticsRevisionSequence,
               prefix: target,
               log: false
             )

    assert next_default(target) == 701
    assert sequence(legacy) == [[700, true]]

    assert [[700]] ==
             TestRepo.query!("SELECT revision FROM #{target}.diagnostics_issue_changes").rows
  end

  defp sequence(schema),
    do: TestRepo.query!("SELECT last_value, is_called FROM #{schema}.#{@name}").rows

  defp next_default(schema) do
    [[expr]] =
      TestRepo.query!(
        "SELECT column_default FROM information_schema.columns WHERE table_schema=$1 AND table_name='diagnostics_issue_changes' AND column_name='revision'",
        [schema]
      ).rows

    [[n]] = TestRepo.query!("SELECT #{expr}").rows
    n
  end
end
