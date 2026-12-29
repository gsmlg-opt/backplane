defmodule Backplane.Memory.Distill.Receipt do
  @moduledoc "Completed observation identities, independent of source arrival order."

  use Ecto.Schema

  @primary_key false
  schema "memory_distillation_receipts" do
    field(:subject_id, :string, primary_key: true)
    field(:event_id, Ecto.UUID, primary_key: true)
    field(:inserted_at, :utc_datetime_usec)
  end
end
