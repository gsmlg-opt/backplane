defmodule Backplane.Memory.ShellHistory.Distillation.Candidate do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "shell_history_distillation_candidates" do
    field(:task_id, Ecto.UUID)
    field(:digest, :string)
    field(:fingerprint, :string)
    field(:payload, :map, default: %{})
    field(:evidence_ids, {:array, Ecto.UUID}, default: [])
    field(:status, :string, default: "pending_confirmation")
    field(:reason, :string)
    field(:memory_record_id, Ecto.UUID)
    field(:owns_record, :boolean, default: false)
    field(:record_guard, :string)
    field(:withdraw_if_unsupported, :boolean, default: false)
    field(:confirmed_at, :utc_datetime_usec)
    field(:withdrawal_status, :string)
    timestamps(type: :utc_datetime_usec)
  end
end
