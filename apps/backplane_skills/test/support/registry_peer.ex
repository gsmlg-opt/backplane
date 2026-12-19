defmodule BackplaneSkills.RegistryPeer do
  @moduledoc false

  alias Backplane.Repo
  alias Backplane.Skills.{ProtocolChanges, Registry}

  # This runs inside a separate BEAM with its own listener, PubSub and ETS.
  def boot(database) do
    for app <- [:postgrex, :ecto_sql, :phoenix_pubsub] do
      {:ok, _} = Application.ensure_all_started(app)
    end

    Application.put_env(
      :backplane_system,
      Repo,
      Keyword.merge(database, pool_size: 2, log: false)
    )

    children = [
      Repo,
      {Phoenix.PubSub, name: Backplane.PubSub},
      ProtocolChanges,
      {Task.Supervisor, name: Backplane.Skills.IndexSupervisor},
      Registry
    ]

    {:ok, supervisor} = Supervisor.start_link(children, name: __MODULE__, strategy: :one_for_one)
    Process.unlink(supervisor)
    Registry.refresh()
  end
end
