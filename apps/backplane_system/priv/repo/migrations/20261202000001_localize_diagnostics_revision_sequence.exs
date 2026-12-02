defmodule Backplane.Repo.Migrations.LocalizeDiagnosticsRevisionSequence do
  use Ecto.Migration

  # An earlier prefixed install could bind its column to a sequence in the
  # connection's search_path. Keep the old object intact for its other users.
  def up do
    schema = prefix() || current_schema()
    table = qualified(schema, "diagnostics_issue_changes")
    sequence = qualified(schema, "diagnostics_issue_change_revisions")

    repo().query!("LOCK TABLE #{table} IN ACCESS EXCLUSIVE MODE")

    [[owner, name]] =
      repo().query!(
        """
        SELECT n.nspname, s.relname
        FROM pg_attrdef d
        JOIN pg_attribute a ON (a.attrelid, a.attnum) = (d.adrelid, d.adnum)
        JOIN pg_depend dep ON dep.classid = 'pg_attrdef'::regclass AND dep.objid = d.oid
        JOIN pg_class s ON dep.refclassid = 'pg_class'::regclass AND dep.refobjid = s.oid
        JOIN pg_namespace n ON n.oid = s.relnamespace
        WHERE d.adrelid = $1::text::regclass AND a.attname = 'revision' AND s.relkind = 'S'
        """,
        [table]
      ).rows

    if {owner, name} != {schema, "diagnostics_issue_change_revisions"} do
      [[last, called]] =
        repo().query!("SELECT last_value, is_called FROM #{qualified(owner, name)}").rows

      repo().query!("CREATE SEQUENCE #{sequence}")
      repo().query!("SELECT setval($1::text::regclass, $2, $3)", [sequence, last, called])
      literal = String.replace(sequence, "'", "''")

      repo().query!(
        "ALTER TABLE #{table} ALTER COLUMN revision SET DEFAULT nextval('#{literal}'::regclass)"
      )
    end
  end

  # The corrected binding is also valid for the previous application.
  def down, do: :ok

  defp current_schema do
    [[schema]] = repo().query!("SELECT current_schema()").rows
    schema
  end

  defp qualified(schema, name) do
    Enum.map_join([schema, name], ".", fn part -> ~s("#{String.replace(part, "\"", "\"\"")}") end)
  end
end
