defmodule Backplane.Memory.ShellHistory.Distillation.Evidence do
  @moduledoc "Private, task-scoped evidence events; never published to bpm_events."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "shell_history_distillation_evidence" do
    field(:task_id, Ecto.UUID)
    field(:ordinal, :integer)
    field(:version, :integer)
    field(:summary, :string)
    field(:basis, :string)
    field(:validation, :string)
    field(:revoked_at, :utc_datetime_usec)
    timestamps(type: :utc_datetime_usec)
  end
end
