defmodule Backplane.Repo.Migrations.AddHostSkillSelection do
  use Ecto.Migration

  def change do
    alter table(:skill_hosts) do
      add :skill_selection, :map, null: false, default: %{}
    end
  end
end
