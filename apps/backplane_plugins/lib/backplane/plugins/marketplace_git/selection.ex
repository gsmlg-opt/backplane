defmodule Backplane.Plugins.MarketplaceGit.Selection do
  @moduledoc false
  import Ecto.Query
  alias Backplane.{Plugins, Repo}
  alias Backplane.Plugins.{Marketplace, Marketplaces, Plugin, Release}

  # Bump for any change to Git projection or deterministic commit metadata.
  @projection_version 1
  @max_batch 20
  @max_bytes 33_554_432

  # One statement also distinguishes a missing marketplace from an empty one.
  # octet_length(bytea) lets PostgreSQL plan batches without sending the archive.
  def current(slug) do
    winners = Marketplaces.preferred_release_ids(slug, nil)

    ranked =
      from r in Release,
        join: p in Plugin,
        on: p.id == r.plugin_id,
        where: r.id in subquery(winners),
        select: %{
          identity: p.identity,
          plugin_id: r.plugin_id,
          release_id: r.id,
          artifact_digest: r.artifact_digest,
          artifact_bytes: fragment("octet_length(?)", r.artifact),
          name: fragment("?->>'name'", r.manifest)
        }

    query =
      from m in Marketplace,
        where: m.slug == ^slug,
        left_join: r in subquery(ranked),
        on: true,
        order_by: r.plugin_id,
        select:
          {m.id,
           %{
             identity: r.identity,
             plugin_id: r.plugin_id,
             release_id: r.release_id,
             artifact_digest: r.artifact_digest,
             artifact_bytes: r.artifact_bytes,
             manifest: %{"name" => r.name}
           }}

    :telemetry.execute([:backplane, :plugins, :marketplace_git, :rank], %{count: 1}, %{})

    case Repo.all(query) do
      [] ->
        {:error, :not_found}

      [{market_id, _} | _] = rows ->
        selected = for {_, %{release_id: id} = release} <- rows, not is_nil(id), do: release

        tree =
          {@projection_version, market_id, slug, identities(selected),
           Enum.map(selected, & &1.artifact_bytes)}

        key = :crypto.hash(:sha256, :erlang.term_to_binary(tree, [:deterministic]))
        {:ok, key, selected}
    end
  end

  def identities(releases) do
    releases
    |> Enum.map(
      &{&1.plugin_id, &1.release_id, &1.artifact_digest, &1.identity, &1.manifest["name"]}
    )
    |> Enum.sort()
  end

  # Only the selected winner tuples from current/1 can enter this stream.
  # Enforce lengths again in SQL in case a release changed between reads.
  def artifacts(selected) do
    selected
    |> Stream.chunk_while({[], 0}, &batch/2, &flush/1)
    |> Stream.flat_map(&read_batch/1)
  end

  defp batch(release, {rows, bytes}) do
    next = bytes + release.artifact_bytes

    if rows != [] and (length(rows) >= @max_batch or next > @max_bytes) do
      {:cont, Enum.reverse(rows), {[release], release.artifact_bytes}}
    else
      {:cont, {[release | rows], next}}
    end
  end

  defp flush({[], _} = acc), do: {:cont, acc}
  defp flush({rows, _} = acc), do: {:cont, Enum.reverse(rows), acc}

  defp read_batch([%{artifact_bytes: bytes} = row]) when bytes > @max_bytes,
    do: [{row, {:error, :archive_too_large}}]

  defp read_batch(rows) do
    targets =
      Enum.reduce(rows, dynamic(false), fn release, acc ->
        dynamic(
          [r],
          ^acc or
            (r.id == ^release.release_id and r.plugin_id == ^release.plugin_id and
               r.artifact_digest == ^release.artifact_digest and
               fragment("octet_length(?)", r.artifact) == ^release.artifact_bytes)
        )
      end)

    bytes =
      Repo.all(from r in Release, where: ^targets, select: {r.id, r.artifact})
      |> Map.new()

    for row <- rows,
        do: {row, Plugins.verify_artifact(bytes[row.release_id], row.artifact_digest)}
  end
end
