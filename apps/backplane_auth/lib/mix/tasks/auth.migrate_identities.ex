defmodule Mix.Tasks.Auth.MigrateIdentities do
  use Mix.Task

  @shortdoc "Imports legacy users and identities and completes canonical cutover"

  @impl true
  def run(["--confirm-maintenance"]) do
    Mix.Task.run("app.config")
    Backplane.Auth.IdentityMigration.Command.cutover()
  end

  def run(_args) do
    Mix.raise(
      "Stop all gateway nodes first, then run mix auth.migrate_identities --confirm-maintenance"
    )
  end
end
