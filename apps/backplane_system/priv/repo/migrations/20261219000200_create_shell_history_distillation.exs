defmodule Backplane.Repo.Migrations.CreateShellHistoryDistillation do
  use Ecto.Migration

  def change do
    create table(:shell_history_distillation_tasks, primary_key: false) do
      add(:id, :uuid, primary_key: true)
      add(:group_id, :text, null: false)
      add(:origin_host_id, :text, null: false)
      add(:origin_account, :text, null: false)
      add(:generation, :bigint, null: false)
      add(:request_key, :text, null: false)
      add(:digest, :text, null: false)
      add(:subjects, {:array, :map}, null: false, default: [])
      add(:subject_keys, {:array, :text}, null: false, default: [])
      add(:property, :text, null: false)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:status, :text, null: false, default: "awaiting_model")
      add(:model, :text)
      add(:model_authorization_digest, :text)
      add(:model_authorization_version, :integer, null: false, default: 0)
      add(:model_expires_at, :utc_datetime_usec)
      add(:max_calls, :integer, null: false, default: 0)
      add(:calls_used, :integer, null: false, default: 0)
      add(:run_token, :uuid)
      add(:lease_expires_at, :utc_datetime_usec)
      add(:last_error, :text)
      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(
        :shell_history_distillation_tasks,
        [:group_id, :origin_host_id, :origin_account, :generation, :request_key],
        name: :shell_distillation_task_request_index
      )
    )

    create table(:shell_history_distillation_evidence, primary_key: false) do
      add(:id, :uuid, primary_key: true)

      add(
        :task_id,
        references(:shell_history_distillation_tasks, type: :uuid, on_delete: :delete_all),
        null: false
      )

      add(:ordinal, :integer, null: false)
      add(:version, :integer, null: false)
      add(:summary, :text)
      add(:basis, :text, null: false)
      add(:validation, :text)
      add(:revoked_at, :utc_datetime_usec)
      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(:shell_history_distillation_evidence, [:task_id, :ordinal],
        name: :shell_distillation_evidence_ordinal_index
      )
    )

    create table(:shell_history_distillation_sources, primary_key: false) do
      add(:id, :uuid, primary_key: true)

      add(
        :evidence_id,
        references(:shell_history_distillation_evidence, type: :uuid, on_delete: :delete_all),
        null: false
      )

      add(
        :task_id,
        references(:shell_history_distillation_tasks, type: :uuid, on_delete: :delete_all),
        null: false
      )

      add(:host_id, :text, null: false)
      add(:event_id, :text, null: false)
      add(:revision, :bigint, null: false)
    end

    create(
      unique_index(:shell_history_distillation_sources, [:evidence_id, :host_id, :event_id],
        name: :shell_distillation_source_index
      )
    )

    create(index(:shell_history_distillation_sources, [:task_id]))
    create(index(:shell_history_distillation_sources, [:host_id, :event_id]))

    create table(:shell_history_distillation_candidates, primary_key: false) do
      add(:id, :uuid, primary_key: true)

      add(
        :task_id,
        references(:shell_history_distillation_tasks, type: :uuid, on_delete: :delete_all),
        null: false
      )

      add(:digest, :text, null: false)
      add(:fingerprint, :text, null: false)
      add(:payload, :map, null: false, default: %{})
      add(:evidence_ids, {:array, :uuid}, null: false, default: [])
      add(:status, :text, null: false, default: "pending_confirmation")
      add(:reason, :text)

      add(:memory_record_id, references(:memory_records, type: :uuid, on_delete: :nilify_all))
      add(:owns_record, :boolean, null: false, default: false)
      add(:record_guard, :text)
      add(:withdraw_if_unsupported, :boolean, null: false, default: false)
      add(:confirmed_at, :utc_datetime_usec)
      add(:withdrawal_status, :text)
      timestamps(type: :utc_datetime_usec)
    end

    create(
      unique_index(:shell_history_distillation_candidates, [:task_id, :fingerprint],
        name: :shell_distillation_candidate_fingerprint_index
      )
    )

    create(index(:shell_history_distillation_candidates, [:memory_record_id]))
  end
end
