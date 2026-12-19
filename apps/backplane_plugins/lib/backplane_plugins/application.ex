defmodule BackplanePlugins.Application do
  @moduledoc false
  use Application

  def start(_type, _args) do
    scheduler =
      if Application.get_env(:backplane_plugins, :sync_enabled, true),
        do: [Backplane.Plugins.Scheduler],
        else: []

    children = [
      Backplane.Plugins.MarketplaceGit.Cache,
      {Task.Supervisor, name: Backplane.Plugins.SyncSupervisor, max_children: 16}
      | scheduler
    ]

    Supervisor.start_link(children,
      strategy: :one_for_one,
      name: BackplanePlugins.Supervisor
    )
  end
end
