defmodule Backplane.Memory.ShellHistory.Distillation.Worker do
  @moduledoc "Runs only explicitly authorized History proposals; job arguments contain no content."

  use Styx.Worker, queue: :memory, max_attempts: 3

  alias Backplane.Memory.ShellHistory.Distillation

  @impl Styx.Worker
  def perform(%Styx.Job{
        args: %{"task_id" => id, "authorization_version" => version}
      })
      when is_binary(id) and is_integer(version) do
    Distillation.run(id, version)
  end

  def perform(%Styx.Job{}), do: {:cancel, :invalid_arguments}

  def enqueue(task) do
    %{task_id: task.id, authorization_version: task.model_authorization_version}
    |> new(unique: [period: :infinity, keys: [:task_id, :authorization_version]])
    |> Styx.insert()
  end
end
