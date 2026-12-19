defmodule Backplane.Memory.Workers.HostSnapshotWorker do
  @moduledoc """
  Drains jobs inserted by older gateways. Snapshots are capture events only.
  Keep the worker name until all pre-upgrade jobs and retries have expired.
  """

  use Styx.Worker, queue: :memory, max_attempts: 5

  @impl Styx.Worker
  def perform(%Styx.Job{args: %{"event_id" => id}}) when is_binary(id), do: :ok
  def perform(%Styx.Job{}), do: {:cancel, :invalid_arguments}
end
