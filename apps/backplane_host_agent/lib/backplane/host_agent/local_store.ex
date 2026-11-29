defmodule Backplane.HostAgent.LocalStore do
  @moduledoc """
  Small local target lookup helpers for the host agent.
  """

  def paths_by_name(targets, enabled_only? \\ true) do
    targets
    |> Enum.group_by(&field(&1, :name))
    |> Map.new(fn {name, group} ->
      # Only the agents target supports multiple deployment directories.
      group = if name == "agents", do: group, else: Enum.take(group, 1)

      paths =
        for target <- group,
            not enabled_only? or field(target, :enabled, true),
            do: field(target, :path)

      {name, Enum.uniq(paths)}
    end)
  end

  def field(map, key, default \\ nil) do
    Map.get(map, key, Map.get(map, Atom.to_string(key), default))
  end
end
