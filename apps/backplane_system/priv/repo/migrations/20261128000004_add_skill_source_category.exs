defmodule Backplane.Repo.Migrations.AddSkillSourceCategory do
  use Ecto.Migration

  def change do
    alter table(:skill_sources) do
      add :category, :text
    end
  end
end
