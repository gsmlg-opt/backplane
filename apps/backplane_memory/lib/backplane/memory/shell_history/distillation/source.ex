defmodule Backplane.Memory.ShellHistory.Distillation.Source do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "shell_history_distillation_sources" do
    field(:task_id, Ecto.UUID)
    field(:evidence_id, Ecto.UUID)
    field(:host_id, :string)
    field(:event_id, :string)
    field(:revision, :integer)
  end
end
