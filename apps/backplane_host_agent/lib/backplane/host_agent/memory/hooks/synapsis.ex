defmodule Backplane.HostAgent.Memory.Hooks.Synapsis do
  @moduledoc "Normalizes Synapsis lifecycle hooks using schema 1.0."

  alias Backplane.HostAgent.Memory.Hooks.Lifecycle

  defdelegate supported_hooks(), to: Lifecycle

  def normalize(hook, source, runtime), do: Lifecycle.normalize("synapsis", hook, source, runtime)
end
