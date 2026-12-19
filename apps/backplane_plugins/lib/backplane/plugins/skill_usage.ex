defmodule Backplane.Plugins.SkillUsage do
  @moduledoc "Reverse lookup by exact input identity, without decoding any plugin archive."
  import Ecto.Query
  alias Backplane.Plugins.{Build, Installation, Marketplaces, Plugin, Release}
  alias Backplane.Repo
  alias Backplane.Skills.{Host, HostAssignment, HostSkillSelection, Revision, Skill}

  def revisions(skill_id) do
    Repo.all(
      from r in Revision,
        where: r.skill_id == ^skill_id,
        order_by: [desc: r.published_at, desc: r.revision],
        select: r.revision
    )
  end

  def page(skill_id, revision \\ nil, opts \\ []) do
    query =
      from i in Build.Input,
        join: b in Build,
        on: b.id == i.build_id,
        join: r in Release,
        on: r.id == b.release_id,
        join: p in Plugin,
        on: p.id == r.plugin_id,
        where: i.skill_id == ^skill_id

    query = if revision, do: where(query, [i], i.revision == ^revision), else: query

    counts =
      Repo.one(
        from [i, b, r, p] in query,
          select: %{
            total: count(i.path),
            builds: count(b.id, :distinct),
            releases: count(r.id, :distinct),
            plugins: count(p.id, :distinct)
          }
      )

    size = Keyword.get(opts, :page_size, 20) |> max(1) |> min(1000)
    page = Keyword.get(opts, :page, 1) |> min(div(counts.total + size - 1, size)) |> max(1)

    rows =
      Repo.all(
        from [i, b, r, p] in query,
          order_by: [desc: r.inserted_at, desc: r.id, asc: b.id, asc: i.path],
          offset: ^((page - 1) * size),
          limit: ^size,
          select: %{
            path: i.path,
            revision: i.revision,
            build_id: b.id,
            release_id: r.id,
            version: r.upstream_version,
            plugin_id: p.id,
            identity: p.identity
          }
      )

    ids = Enum.map(rows, & &1.release_id) |> Enum.uniq()
    markets = ids |> Marketplaces.release_states() |> Enum.group_by(& &1.release_id)
    targets = installations(ids)

    rows =
      Enum.map(rows, fn row ->
        Map.merge(row, %{
          markets: Map.get(markets, row.release_id, []),
          installations: Map.get(targets, row.release_id, [])
        })
      end)

    Map.merge(counts, %{rows: rows, page: page, page_size: size})
  end

  defp installations(ids) do
    Repo.all(
      from i in Installation,
        where: i.desired_release_id in ^ids or i.actual_release_id in ^ids,
        order_by: i.target,
        select:
          map(i, [:target, :desired_release_id, :actual_release_id, :enabled, :actual_enabled])
    )
    |> Enum.flat_map(fn install ->
      for id <- Enum.uniq([install.desired_release_id, install.actual_release_id]), id in ids do
        {id, install}
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "Current direct host selection follows the Skill, independent of every packaged pin."
  def direct_hosts(%Skill{enabled: true} = skill) do
    query =
      from h in Host,
        left_join: a in HostAssignment,
        on: a.host_id == h.id and a.skill_id == ^skill.id,
        where: is_nil(a.id) or a.enabled,
        order_by: [h.name, h.id],
        select: struct(h, [:id, :name, :skill_selection])

    available =
      (skill.source_kind == "archive" and is_binary(skill.archive_ref)) or
        Repo.exists?(
          from r in Revision,
            where:
              r.skill_id == ^skill.id and
                r.revision == ^(skill.current_revision || "") and not is_nil(r.blob_ref)
        )

    if available do
      Enum.filter(
        Repo.all(query),
        &HostSkillSelection.selected?(HostSkillSelection.settings(&1), skill)
      )
    else
      []
    end
  end

  def direct_hosts(_), do: []
end
