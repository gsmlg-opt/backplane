defmodule Backplane.Memory.Workers.DistillWorker do
  @moduledoc "Runs the memory agent over one claimed session; failures are recorded, never silent."

  use Styx.Worker, queue: :llm, max_attempts: 1

  alias Backplane.Memory.{Distill, Distillations}

  @impl Styx.Worker
  def perform(%Styx.Job{args: %{"subject_id" => subject_id} = args}) do
    Distill.run(subject_id, attempt: args["attempt"])
  rescue
    exception ->
      claim =
        if is_integer(args["attempt"]),
          do: %{subject_id: subject_id, attempts: args["attempt"]},
          else: subject_id

      Distillations.fail(claim, Exception.message(exception))
  end
end
