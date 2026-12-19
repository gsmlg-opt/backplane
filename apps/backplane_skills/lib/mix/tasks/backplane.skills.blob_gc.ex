defmodule Mix.Tasks.Backplane.Skills.BlobGc do
  use Mix.Task

  @shortdoc "Preview unreferenced skill archives or run an explicitly confirmed sweep"
  @moduledoc """
  Read docs/skill-blob-gc.md before using --apply. Default mode is read-only.
  """
  @requirements ["app.start"]

  @impl true
  def run(args) do
    {opts, rest} =
      OptionParser.parse!(args,
        strict: [
          apply: :boolean,
          confirm_root: :string,
          exclusive_store: :boolean,
          writers_upgraded: :boolean,
          grace_seconds: :integer
        ]
      )

    if rest != [], do: Mix.raise("Unexpected positional arguments")

    case Backplane.Skills.Blob.GC.run(opts) do
      {:ok, report} ->
        Mix.shell().info(inspect(report, pretty: true, limit: :infinity))

        if report.blocked != [] or report.errors != [],
          do: Mix.raise("Blob collection did not complete. Review the report above.")

      {:error, reason} ->
        Mix.raise("Cannot inspect skill store: #{inspect(reason)}")
    end
  end
end
