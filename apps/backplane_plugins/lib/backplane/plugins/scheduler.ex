defmodule Backplane.Plugins.Scheduler do
  @moduledoc "Scans a bounded page of due plugin sources every 30 seconds."
  use GenServer
  alias Backplane.Plugins.Sync

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    schedule()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:tick, running) do
    tasks =
      Sync.Run.due_ids(4)
      |> Enum.reject(&(&1 in Map.values(running)))
      |> Enum.reduce(running, fn id, tasks ->
        case Sync.start(id, trigger: :scheduled) do
          {:ok, task} -> Map.put(tasks, task.ref, id)
          {:error, :sync_busy} -> tasks
        end
      end)

    schedule()
    {:noreply, tasks}
  end

  def handle_info({ref, _result}, tasks) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, Map.delete(tasks, ref)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, tasks),
    do: {:noreply, Map.delete(tasks, ref)}

  defp schedule, do: Process.send_after(self(), :tick, 30_000)
end
