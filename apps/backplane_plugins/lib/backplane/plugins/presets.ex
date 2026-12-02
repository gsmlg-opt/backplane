defmodule Backplane.Plugins.Presets do
  @moduledoc "Built-in upstream marketplaces for whole-source synchronization."

  import Ecto.Query
  alias Backplane.{Plugins, Repo}
  alias Backplane.Plugins.Source

  @doc "Reuse the configured source when operators open the same built-in marketplace."
  def open_source(preset, attrs \\ %{}) do
    Repo.transact(fn ->
      Ecto.Adapters.SQL.query!(Repo, "SELECT pg_advisory_xact_lock(hashtext($1))", [
        "plugin-preset:" <> preset.id
      ])

      query =
        from s in Source,
          where:
            s.kind == "marketplace" and s.url == ^preset.url and s.ref == ^preset.ref and
              s.path == ^preset.path,
          order_by: [asc: s.inserted_at, asc: s.id],
          limit: 1

      case Repo.one(query) do
        nil ->
          preset
          |> Map.take([:name, :url, :ref, :path])
          |> Map.put(:kind, "marketplace")
          |> Map.merge(attrs)
          |> Plugins.create_source()

        source ->
          {:ok, source}
      end
    end)
  end

  def builtin?(%Source{} = source), do: Enum.any?(list(), &matches?(&1, source))

  def matches?(preset, %Source{} = source) do
    source.kind == "marketplace" and source.url == preset.url and source.ref == preset.ref and
      source.path == preset.path
  end

  def list do
    [
      %{
        id: "openai",
        name: "OpenAI Plugins",
        description: "OpenAI’s curated Codex marketplace.",
        url: "https://github.com/openai/plugins",
        ref: "main",
        path: ".agents/plugins/marketplace.json"
      },
      %{
        id: "cursor",
        name: "Cursor Plugins",
        description: "Cursor’s official marketplace of first-party and partner plugins.",
        url: "https://github.com/cursor/plugins",
        ref: "main",
        path: ".cursor-plugin/marketplace.json"
      }
    ]
  end
end
