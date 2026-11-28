defmodule Backplane.Repo.Migrations.RequireEnabledGithubSkills do
  use Ecto.Migration

  def up do
    create constraint(:skills, :skills_github_enabled_check,
             check: "source_kind IS DISTINCT FROM 'github' OR enabled IS TRUE",
             validate: false
           )

    execute("""
    UPDATE skills SET enabled = TRUE
    WHERE source_kind = 'github' AND enabled IS DISTINCT FROM TRUE
    """)

    execute("ALTER TABLE skills VALIDATE CONSTRAINT skills_github_enabled_check")
  end

  def down do
    drop constraint(:skills, :skills_github_enabled_check)
  end
end
