defmodule Backplane.HostAgent.Memory.Hooks.Sigma do
  @moduledoc "Normalizes Sigma lifecycle hooks using schema 1.0."

  alias Backplane.HostAgent.Memory.Hooks.Lifecycle

  defdelegate supported_hooks(), to: Lifecycle

  def normalize(hook, source, runtime), do: Lifecycle.normalize("sigma", hook, source, runtime)
end
