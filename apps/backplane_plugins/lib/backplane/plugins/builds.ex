defmodule Backplane.Plugins.Builds do
  @moduledoc """
  Immutable composition evidence, independent of publication and of Skill lifetime.

  A release identifies bytes. A build identifies the selected base, exact inputs
  and hosted services used to produce those bytes. Only verified pins participate
  in reverse lookups.
  """
  import Ecto.Query
  alias Backplane.{Plugins, Repo}
  alias Backplane.PluginProtocol.Archive
  alias Backplane.Plugins.{Build, Release}
  alias Backplane.Plugins.Build.Input

  def list(release_id) do
    Repo.all(
      from b in Build,
        where: b.release_id == ^release_id,
        order_by: [asc: b.inserted_at, asc: b.id],
        preload: [:inputs]
    )
  end

  @doc "Version and build identifiers for a base picker. Does not load package bytes."
  def bases(plugin_id) do
    Repo.all(
      from r in Release,
        left_join: b in Build,
        on: b.release_id == r.id,
        where: r.plugin_id == ^plugin_id,
        order_by: [desc: r.inserted_at, desc: r.id, asc: b.inserted_at, asc: b.id],
        select: %{release_id: r.id, version: r.upstream_version, build_id: b.id}
    )
  end

  def select_base(release, requested, snapshot) do
    case {list(release.id), requested} do
      {[], nil} ->
        {:ok, historical(release, snapshot)}

      {[build], nil} ->
        {:ok, build}

      {_, nil} ->
        {:error, :ambiguous_build}

      {builds, id} ->
        case Enum.find(builds, &(&1.id == id)) do
          nil -> {:error, :invalid_build}
          build -> {:ok, build}
        end
    end
  end

  def pins(inputs) do
    for %{kind: "pinned"} = input <- inputs do
      %{
        "name" => Path.basename(input.path),
        "skill_id" => input.skill_id,
        "revision" => input.revision
      }
    end
  end

  def pinned(name, id, revision, digest) do
    %Input{
      path: "skills/" <> name,
      kind: "pinned",
      skill_id: id,
      revision: revision,
      artifact_digest: digest,
      evidence: "exact_revision"
    }
  end

  @doc false
  def prepare(files, verified \\ [], base \\ nil) do
    known = Map.new(verified, &{&1.path, &1})

    inputs =
      for "skills/" <> path <- Map.keys(files),
          [name, "SKILL.md"] <- [String.split(path, "/")] do
        root = "skills/" <> name
        Map.get(known, root, %Input{path: root, kind: "bundled", evidence: "package_only"})
      end

    %{inputs: Enum.sort_by(inputs, & &1.path), base: base}
  end

  # Called inside the release transaction, including when reusing an artifact.
  # An unchanged save is the selected build itself, never a chain of self-edits.
  @doc false
  def record!(release, %{inputs: inputs, base: base}, provenance, original) do
    base = materialize_base(base)
    base_id = base && base.id
    base_release_id = base && base.release_id
    signature = signature(inputs, provenance)

    if base_release_id != release.id or is_nil(base_id) or
         signature != signature(base.inputs, base.provenance) do
      attrs = %{
        id: Ecto.UUID.generate(),
        release_id: release.id,
        original: original,
        fingerprint:
          Archive.digest(
            :erlang.term_to_binary({base_release_id, base_id, signature}, [:deterministic])
          ),
        provenance: provenance,
        base_release_id: base_release_id,
        base_build_id: base_id,
        inserted_at: DateTime.utc_now()
      }

      case Repo.insert_all(Build, [attrs], on_conflict: :nothing) do
        {1, _} ->
          rows =
            Enum.map(
              inputs,
              &Map.put(Map.from_struct(&1) |> Map.delete(:__meta__), :build_id, attrs.id)
            )

          Repo.insert_all(Input, rows)

        {0, _} when original ->
          # A new compose can race the historical scan of a pre-migration release.
          Repo.update_all(
            from(b in Build,
              where:
                b.release_id == ^release.id and b.fingerprint == ^attrs.fingerprint and
                  not exists(
                    from old in Build, where: old.release_id == ^release.id and old.original
                  )
            ),
            set: [original: true]
          )

        _ ->
          :ok
      end
    end
  end

  # The first edit can arrive before the background scan. Persist the evidence
  # already verified in preparation, so a no-op does not create a second build.
  defp materialize_base(%Build{id: nil} = base) do
    record!(%{id: base.release_id}, %{inputs: base.inputs, base: nil}, base.provenance, true)
    Repo.get_by!(Build, release_id: base.release_id, original: true) |> Repo.preload(:inputs)
  end

  defp materialize_base(base), do: base

  defp signature(inputs, provenance) do
    pins = Enum.map(inputs, &{&1.path, &1.kind, &1.skill_id, &1.revision, &1.artifact_digest})
    endpoints = endpoints(provenance) |> Enum.sort()
    {Enum.sort(pins), endpoints}
  end

  def endpoints(%{"composition" => %{"mcp_endpoints" => names}}) when is_list(names),
    do: Enum.filter(names, &is_binary/1)

  def endpoints(_), do: []

  @doc """
  Scan one page of releases missing their original evidence. Pass the returned
  cursor as :after until it is nil. A later run retries failed archives.
  """
  def backfill(opts \\ []) do
    limit = Keyword.get(opts, :limit, 20) |> max(1) |> min(100)

    query =
      from r in Release,
        left_join: b in Build,
        on: b.release_id == r.id and b.original,
        where: is_nil(b.id),
        order_by: r.id,
        limit: ^(limit + 1),
        select: r.id

    ids =
      case Keyword.get(opts, :after) do
        nil -> Repo.all(query)
        cursor -> Repo.all(where(query, [r], r.id > ^cursor))
      end

    batch = Enum.take(ids, limit)
    cursor = if length(ids) > limit, do: List.last(batch)

    Enum.reduce(batch, %{cursor: cursor, recorded: 0, unknown: 0, failed: 0}, fn id, report ->
      Map.update!(report, backfill_release(id), &(&1 + 1))
    end)
  end

  defp backfill_release(id) do
    with %Release{} = release <- Plugins.get_release(id),
         {:ok, bytes} <- Plugins.verify_artifact(release.artifact, release.artifact_digest),
         {:ok, snapshot} <- Archive.unpack_with_metadata(bytes) do
      build = historical(release, snapshot)

      Repo.transact(fn ->
        record!(release, %{base: nil, inputs: build.inputs}, release.provenance, true)
        {:ok, :recorded}
      end)

      if Enum.any?(build.inputs, &(&1.kind != "pinned")), do: :unknown, else: :recorded
    else
      _ -> :failed
    end
  rescue
    # Each archive is isolated. Never include user content from a decoder in logs.
    _ in [Ecto.ConstraintError, Postgrex.Error, File.Error] -> :failed
  end

  defp historical(release, snapshot) do
    claims =
      case release.provenance do
        %{"composition" => %{"skills" => pins}} when is_list(pins) ->
          pins |> Enum.filter(&is_map/1) |> Enum.group_by(& &1["name"])

        _ ->
          %{}
      end

    inputs =
      Enum.map(prepare(snapshot.files).inputs, fn input ->
        verify_claim(input, Map.get(claims, Path.basename(input.path), []), snapshot)
      end)

    %Build{release_id: release.id, provenance: release.provenance, inputs: inputs}
  end

  defp verify_claim(input, [], _), do: input

  defp verify_claim(input, [claim], snapshot) do
    with {:ok, files, modes, pin} <- Plugins.skill_files(claim),
         true <- files == subtree(snapshot.files, input.path),
         true <- modes == subtree(snapshot.modes, input.path) do
      %{pin | evidence: "verified_history"}
    else
      _ -> %{input | kind: "unknown", evidence: "unverified_claim"}
    end
  end

  defp verify_claim(input, _, _), do: %{input | kind: "unknown", evidence: "conflicting_claims"}

  defp subtree(files, root),
    do: Map.filter(files, fn {path, _} -> String.starts_with?(path, root <> "/") end)
end
