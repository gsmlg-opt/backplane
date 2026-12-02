defmodule Backplane.Repo.Migrations.RequireEnabledGithubSkills do
  use Ecto.Migration

  def up do
    create constraint(:skills, :skills_github_enabled_check,
             check: "source_kind IS DISTINCT FROM 'github' OR enabled IS TRUE",
             validate: false
           )

    execute("""
    UPDATE #{qualified("skills")} SET enabled = TRUE
    WHERE source_kind = 'github' AND enabled IS DISTINCT FROM TRUE
    """)

    execute("ALTER TABLE #{qualified("skills")} VALIDATE CONSTRAINT skills_github_enabled_check")
  end

  def down do
    drop constraint(:skills, :skills_github_enabled_check)
  end

  defp qualified(name) do
    [prefix(), name]
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(".", fn identifier ->
      ~s("#{identifier |> to_string() |> String.replace("\"", "\"\"")}")
    end)
  end
end
