defmodule Backplane.Memory.ShellHistory.Distillation.Task do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "shell_history_distillation_tasks" do
    field(:group_id, :string)
    field(:origin_host_id, :string)
    field(:origin_account, :string)
    field(:generation, :integer)
    field(:request_key, :string)
    field(:digest, :string)
    field(:subjects, {:array, :map}, default: [])
    field(:subject_keys, {:array, :string}, default: [])
    field(:property, :string)
    field(:expires_at, :utc_datetime_usec)
    field(:status, :string, default: "awaiting_model")
    field(:model, :string)
    field(:model_authorization_digest, :string)
    field(:model_authorization_version, :integer, default: 0)
    field(:model_expires_at, :utc_datetime_usec)
    field(:max_calls, :integer, default: 0)
    field(:calls_used, :integer, default: 0)
    field(:run_token, Ecto.UUID)
    field(:lease_expires_at, :utc_datetime_usec)
    field(:last_error, :string)
    timestamps(type: :utc_datetime_usec)
  end
end
