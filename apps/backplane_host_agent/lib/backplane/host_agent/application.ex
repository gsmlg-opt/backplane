defmodule Backplane.HostAgent.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    maybe_attach_telemetry_logger()

    Supervisor.start_link(child_specs(),
      strategy: :one_for_one,
      name: Backplane.HostAgent.Supervisor
    )
  end

  def child_specs do
    api_children = [
      {Registry, keys: :unique, name: Backplane.HostAgent.ConfiguredMCP.Registry},
      Backplane.HostAgent.ConfiguredMCP,
      {DynamicSupervisor,
       strategy: :one_for_one, name: Backplane.HostAgent.ApiForwarderSupervisor},
      Supervisor.child_spec(
        {DynamicSupervisor,
         strategy: :one_for_one, name: Backplane.HostAgent.Diagnostics.RuntimeSupervisor},
        id: Backplane.HostAgent.Diagnostics.RuntimeSupervisor
      )
    ]

    case Application.get_env(:backplane_host_agent, :start_on_application, true) do
      true -> api_children ++ [Backplane.HostAgent.Worker] ++ managed_plugins()
      false -> api_children
    end
  end

  defp managed_plugins do
    case Application.get_env(:backplane_host_agent, :managed_plugins) do
      opts when is_list(opts) and opts != [] -> [{Backplane.HostAgent.PluginPoller, opts}]
      _ -> []
    end
  end

  defp maybe_attach_telemetry_logger do
    if Application.get_env(:backplane_host_agent, :telemetry_logger, false) do
      Backplane.HostAgent.TelemetryLogger.attach()
    else
      :ok
    end
  end
end
