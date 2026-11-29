defmodule Mix.Tasks.Auth.Preflight do
  use Mix.Task

  @shortdoc "Reports Backplane identity cutover prerequisites without changing data"

  @impl true
  def run([]) do
    Mix.Task.run("app.config")
    Backplane.Auth.IdentityMigration.Command.preflight()
  end

  def run(_args), do: Mix.raise("Usage: mix auth.preflight")
end
