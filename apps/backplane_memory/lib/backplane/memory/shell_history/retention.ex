defmodule Backplane.Memory.ShellHistory.Retention do
  @moduledoc "Bounded expiration sweeps for history, independent of active connections."
  use GenServer
  import Ecto.Query

  def start_link(_), do: GenServer.start_link(__MODULE__, :ok)
  @impl true
  def init(:ok) do
    repo = Application.fetch_env!(:backplane_memory, :repo)

    if repo.config()[:pool] != Ecto.Adapters.SQL.Sandbox do
      Process.send_after(self(), :expire, 60_000)
    end

    {:ok, :ok}
  end

  @impl true
  def handle_info(:expire, _state) do
    schedule(if sweep() == :more, do: 5_000, else: 300_000)
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError] -> schedule(300_000)
  end

  def sweep do
    repo = Application.fetch_env!(:backplane_memory, :repo)
    now = System.system_time(:second)

    groups =
      repo.all(
        from(e in "shell_history_entries",
          where: e.expires_at <= ^now,
          distinct: true,
          select: e.group_id,
          limit: 20
        )
      )

    counts = Enum.map(groups, &Backplane.Memory.ShellHistory.expire/1)

    repo.delete_all(
      from(t in "shell_history_tasks", where: t.expires_at <= ^now or t.remaining == 0),
      log: false
    )

    if length(groups) == 20 or {:ok, 100} in counts, do: :more, else: :ok
  end

  defp schedule(ms) do
    Process.send_after(self(), :expire, ms)
    {:noreply, :ok}
  end
end
