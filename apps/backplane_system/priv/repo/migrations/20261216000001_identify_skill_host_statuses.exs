defmodule Backplane.Repo.Migrations.IdentifySkillHostStatuses do
  use Ecto.Migration

  def up do
    alter table(:skill_host_statuses) do
      add :skill_key, :text
    end

    statuses = qualified("skill_host_statuses")

    execute """
    UPDATE #{statuses}
    SET skill_key = COALESCE('id:' || NULLIF(skill_id, ''),
                             'slug:' || NULLIF(skill_slug, ''),
                             'name:' || skill_name)
    """

    # Name-based storage can retain an older row after a skill is renamed.
    # Keep that history while directing new reports to its most recent row.
    execute """
    WITH ranked AS (
      SELECT id,
             row_number() OVER (
               PARTITION BY host_id, skill_key
               ORDER BY updated_at DESC, inserted_at DESC, id DESC
             ) AS position
      FROM #{statuses}
    )
    UPDATE #{statuses} AS statuses
    SET skill_key = 'historical:' || statuses.id
    FROM ranked
    WHERE statuses.id = ranked.id AND ranked.position > 1
    """

    alter table(:skill_host_statuses) do
      modify :skill_key, :text, null: false
    end

    create unique_index(:skill_host_statuses, [:host_id, :skill_key])
    drop index(:skill_host_statuses, [:host_id, :skill_name])
  end

  def down do
    statuses = qualified("skill_host_statuses")

    execute """
    DO $$ BEGIN
      IF EXISTS (
        SELECT 1 FROM #{statuses} GROUP BY host_id, skill_name HAVING count(*) > 1
      ) THEN
        RAISE EXCEPTION 'Resolve same-name skill statuses on each host before rollback';
      END IF;
    END $$
    """

    create unique_index(:skill_host_statuses, [:host_id, :skill_name])
    drop index(:skill_host_statuses, [:host_id, :skill_key])

    alter table(:skill_host_statuses) do
      remove :skill_key
    end
  end

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{String.replace(identifier, "\"", "\"\"")}")
    end)
  end
end
