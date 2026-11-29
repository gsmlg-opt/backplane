defmodule Backplane.Auth.HostCommand do
  @moduledoc "Trusted-host command for inviting users to the public account portal."
  alias Backplane.Auth.Lifecycle

  def run(["invite", email]) do
    case Lifecycle.invite(email) do
      {:ok, _} ->
        :ok

      _ ->
        raise "Invitation could not be queued. Check the running gateway and mail configuration."
    end
  end

  def run(_), do: raise(ArgumentError, "Expected invite EMAIL")
end
