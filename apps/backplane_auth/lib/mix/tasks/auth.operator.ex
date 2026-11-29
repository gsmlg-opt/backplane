defmodule Mix.Tasks.Auth.Operator do
  use Mix.Task
  @shortdoc "Invite a user to the public account portal"
  def run(args) do
    case args do
      ["invite", _] -> Mix.Task.run("app.start")
      _ -> :ok
    end

    Mix.shell().info(to_string(Backplane.Auth.HostCommand.run(args)))
  end
end
