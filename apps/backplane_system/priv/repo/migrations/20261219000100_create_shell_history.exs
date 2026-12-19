defmodule Backplane.Repo.Migrations.CreateShellHistory do
  use Ecto.Migration

  def change do
    create table(:shell_history_groups, primary_key: false) do
      add :group_id, :text, primary_key: true
      add :watermark, :bigint, null: false, default: 0
    end

    # A registered host identity belongs to exactly one OS account and group.
    create table(:shell_history_devices, primary_key: false) do
      add :host_id, :text, primary_key: true

      add :group_id, references(:shell_history_groups, column: :group_id, type: :text),
        null: false

      add :account, :text, null: false
      add :permissions, {:array, :text}, null: false
      add :generation, :bigint, null: false
      add :expires_at, :bigint, null: false
      add :ack_cursor, :bigint, null: false, default: 0
    end

    # Compact change stream. A tombstone keeps identity and order, never command text.
    create table(:shell_history_entries, primary_key: false) do
      add :group_id, :text, primary_key: true
      add :host_id, :text, primary_key: true
      add :event_id, :text, primary_key: true
      add :revision, :bigint, null: false
      add :position, :bigint, null: false
      add :expires_at, :bigint
      add :body, :map
    end

    create unique_index(:shell_history_entries, [:group_id, :position])
    create index(:shell_history_entries, [:group_id, :expires_at])

    create table(:shell_history_tasks, primary_key: false) do
      add :task_id, :text, primary_key: true
      add :host_id, :text, null: false
      add :generation, :bigint, null: false
      add :sources, {:array, :text}, null: false
      add :remaining, :integer, null: false
      add :expires_at, :bigint, null: false
    end
  end
end
