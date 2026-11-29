defmodule Backplane.Auth.IdentityMigration.Command do
  @moduledoc "Runs the identity maintenance tasks without starting the gateway."

  alias Backplane.Auth.IdentityMigration
  alias Backplane.Repo

  def preflight do
    with_repo(fn ->
      report = IdentityMigration.preflight()
      print(report)
      if report.conflicts != [], do: raise("Identity preflight found unresolved conflicts")
    end)
  end

  def cutover do
    with_repo(fn ->
      case IdentityMigration.cutover() do
        {:ok, result} ->
          print(result)

        {:error, %{conflicts: _} = report} ->
          print(report)
          raise "Identity cutover blocked by unresolved conflicts"

        {:error, :identity_schema_not_expanded} ->
          raise "Apply the identity expansion migrations before cutover"
      end
    end)
  end

  defp with_repo(fun) do
    {:ok, _apps} = Application.ensure_all_started(:ssl)
    :ok = load_system()
    {:ok, result, _started} = Ecto.Migrator.with_repo(Repo, fn _repo -> fun.() end)
    result
  end

  defp load_system do
    case Application.load(:backplane_system) do
      {:error, {:already_loaded, :backplane_system}} -> :ok
      result -> result
    end
  end

  defp print(result), do: IO.puts(Formata.JSON.encode!(result, pretty: true))
end
