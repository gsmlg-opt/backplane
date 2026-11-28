defmodule Backplane.Skills.SkillSources do
  @moduledoc """
  Context for managing upstream skill sync sources.
  """

  import Ecto.Query
  alias Ecto.Changeset

  alias Backplane.Repo
  alias Backplane.Skills.{Registry, Revision, Skill, SkillSource}

  @inherited_tags_key "github_inherited_tags"
  @document_category_key "github_document_category"
  @sync_token_key "active_sync_token"
  @source_location_fields ~w(source_type url branch path_prefix)a

  @type sync_result :: %{
          synced: non_neg_integer(),
          errors: [{String.t(), term()}],
          published: [%{id: String.t(), revision: String.t()}]
        }

  @doc "List all configured sources."
  @spec list() :: [SkillSource.t()]
  def list do
    SkillSource
    |> order_by([s], asc: s.name)
    |> Repo.all()
  end

  @doc "Fetch a source by ID."
  @spec get(String.t()) :: {:ok, SkillSource.t()} | {:error, :not_found}
  def get(id) do
    case Repo.get(SkillSource, id) do
      nil -> {:error, :not_found}
      source -> {:ok, source}
    end
  end

  @doc "Create a new source."
  @spec create(map()) :: {:ok, SkillSource.t()} | {:error, Ecto.Changeset.t()}
  def create(attrs) do
    %SkillSource{}
    |> SkillSource.changeset(attrs)
    |> Repo.insert()
  end

  @doc "Update a source."
  @spec update(SkillSource.t(), map()) :: {:ok, SkillSource.t()} | {:error, Ecto.Changeset.t()}
  def update(%SkillSource{} = source, attrs) do
    result =
      Repo.transact(fn ->
        case lock_source(source.id) do
          nil ->
            {:error, source |> Changeset.change() |> Changeset.add_error(:id, "does not exist")}

          current ->
            changeset =
              current |> SkillSource.changeset(attrs) |> invalidate_sync_if_location_changed()

            with {:ok, updated} <- Repo.update(changeset) do
              changed? =
                Enum.any?([:sync_tags, :category], &Changeset.changed?(changeset, &1)) and
                  update_member_metadata(current, updated)

              {:ok, {updated, changed?}}
            end
        end
      end)

    with {:ok, {updated, changed?}} <- result do
      if changed?, do: Registry.refresh()
      {:ok, updated}
    end
  end

  defp invalidate_sync_if_location_changed(changeset) do
    if Enum.any?(@source_location_fields, &Changeset.changed?(changeset, &1)) do
      Changeset.put_change(
        changeset,
        :sync_metadata,
        Map.delete(changeset.data.sync_metadata, @sync_token_key)
      )
    else
      changeset
    end
  end

  defp update_member_metadata(source, updated) do
    # Older rows may only have a source URL. It identifies a group only if one branch owns it.
    unique_url? =
      source.source_type == "github" and
        not Repo.exists?(
          from(s in SkillSource,
            where: s.source_type == "github" and s.url == ^source.url and s.id != ^source.id
          )
        )

    members =
      from(s in Skill,
        left_join: r in Revision,
        on: r.skill_id == s.id and r.revision == s.current_revision,
        where: s.source_kind == "github",
        where:
          fragment("?->>'github_source_id'", s.meta) == ^source.id or
            (^unique_url? and s.source_uri == ^source.url and
               is_nil(fragment("?->>'github_source_id'", s.meta))),
        order_by: s.id,
        lock: fragment("FOR UPDATE OF ?", s),
        select: {s, r.manifest}
      )
      |> Repo.all()

    Enum.reduce(members, false, fn {skill, manifest}, changed? ->
      meta = skill.meta || %{}

      inherited =
        case meta[@inherited_tags_key] do
          tags when is_list(tags) -> tags
          _ -> legacy_inherited_tags(manifest, source.sync_tags)
        end

      base_tags = (skill.tags || []) -- inherited
      document_category = document_category(skill, manifest)

      changeset =
        Changeset.change(skill, inherited_attrs(base_tags, document_category, meta, updated))

      Repo.update!(changeset)
      changed? or changeset.changes != %{}
    end)
  end

  defp legacy_inherited_tags(%{"document_metadata" => document}, previous_tags)
       when is_map(document) do
    document_tags = document |> Map.get("tags") |> List.wrap() |> Enum.filter(&is_binary/1)
    (previous_tags || []) -- document_tags
  end

  defp legacy_inherited_tags(_manifest, _previous_tags), do: []

  defp document_category(_skill, %{"document_metadata" => metadata}) do
    case metadata["category"] do
      category when is_binary(category) -> category
      _ -> nil
    end
  end

  defp document_category(skill, _manifest),
    do: Map.get(skill.meta || %{}, @document_category_key, skill.category)

  @doc false
  def put_inherited_metadata(attrs, source) do
    Map.merge(attrs, inherited_attrs(attrs.tags, attrs.category, attrs.meta, source))
  end

  defp inherited_attrs(base_tags, document_category, meta, source) do
    base_tags = Enum.uniq(base_tags)
    inherited = Enum.uniq(source.sync_tags || []) -- base_tags

    %{
      tags: base_tags ++ inherited,
      category: source.category || document_category,
      meta:
        Map.merge(meta, %{
          @inherited_tags_key => inherited,
          @document_category_key => document_category
        })
    }
  end

  @doc "Delete a source and its managed skills."
  @spec delete(SkillSource.t()) :: {:ok, SkillSource.t()} | {:error, Ecto.Changeset.t()}
  def delete(%SkillSource{} = source) do
    result =
      Repo.transact(fn ->
        with {:ok, deleted} <- Repo.delete(source, stale_error_field: :id) do
          Repo.delete_all(owned_skills(source.id))
          {:ok, deleted}
        end
      end)

    with {:ok, _deleted} <- result do
      Registry.refresh()
      result
    end
  end

  @doc "Count total sources."
  @spec count() :: non_neg_integer()
  def count do
    Repo.aggregate(SkillSource, :count, :id)
  end

  @doc """
  Fetch the remote skill list from an upstream source.
  Returns a list of skill entry maps that are available for import.
  """
  @spec list_remote_skills(SkillSource.t()) :: {:ok, [map()]} | {:error, term()}
  def list_remote_skills(%SkillSource{source_type: "github"} = source) do
    Backplane.Skills.Sources.GitHub.list_skills(source)
  end

  def list_remote_skills(%SkillSource{source_type: type}) do
    {:error, {:unsupported_source_type, type}}
  end

  defp sync_skills(source, skill_entries, token) do
    counts = Enum.frequencies_by(skill_entries, & &1.slug)

    results =
      Enum.map(skill_entries, fn entry ->
        result =
          cond do
            entry[:error] ->
              {:error, entry.error}

            not is_list(entry[:files]) or not is_binary(entry[:source_rev]) ->
              {:error, :missing_source_snapshot}

            true ->
              upsert_synced_skill(source, entry, token, counts[entry.slug] == 1)
          end

        {entry.source_path, result}
      end)

    published =
      for {_slug, {:ok, skill}} <- results, do: %{id: skill.id, revision: skill.current_revision}

    synced = length(published)
    errors = for {slug, {:error, reason}} <- results, do: {slug, reason}

    attrs = %{
      last_sync_status: if(errors == [], do: "success", else: "partial"),
      last_sync_error: if(errors == [], do: nil, else: inspect(Enum.take(errors, 3))),
      sync_metadata: %{"last_synced_count" => synced, "last_error_count" => length(errors)}
    }

    # The complete tree proves membership even when individual bundles fail.
    completed = finish_sync(source.id, token, attrs, skill_entries)
    Registry.refresh()

    with {:ok, _source} <- completed do
      {:ok, %{synced: synced, errors: errors, published: published}}
    end
  end

  @doc """
  Reconcile all skills under the configured source path and apply its tags and category.
  """
  @spec sync_from_source(SkillSource.t()) ::
          {:ok, sync_result()} | {:error, term()}
  def sync_from_source(%SkillSource{} = source) do
    # A newer sync or a change to the source location invalidates this snapshot.
    token = Ecto.UUID.generate()

    with {:ok, {current, metadata_changed?}} <- begin_sync(source.id, token) do
      case preview_sync(current) do
        {:ok, entries} ->
          sync_skills(current, entries, token)

        {:error, reason} ->
          attrs = %{
            last_sync_status: "failed",
            last_sync_error: inspect(reason),
            sync_metadata: %{}
          }

          saved = finish_sync(current.id, token, attrs, nil)
          if metadata_changed?, do: Registry.refresh()
          with {:ok, _} <- saved, do: {:error, reason}
      end
    end
  end

  defp begin_sync(id, token) do
    Repo.transact(fn ->
      case lock_source(id) do
        nil ->
          {:error, :source_not_found}

        source ->
          changeset =
            Changeset.change(source,
              sync_metadata: Map.put(source.sync_metadata, @sync_token_key, token)
            )

          with {:ok, started} <- Repo.update(changeset) do
            {:ok, {started, update_member_metadata(source, source)}}
          end
      end
    end)
  end

  defp finish_sync(id, token, attrs, snapshot) do
    Repo.transact(fn ->
      with {:ok, source} <- check_sync_token(lock_source(id), token) do
        attrs = %{
          attrs
          | sync_metadata:
              source.sync_metadata
              |> Map.delete(@sync_token_key)
              |> Map.merge(attrs.sync_metadata)
        }

        with {:ok, updated} <-
               source
               |> Changeset.change(Map.put(attrs, :last_synced_at, DateTime.utc_now()))
               |> Repo.update() do
          if is_list(snapshot), do: remove_missing(id, snapshot)
          {:ok, updated}
        end
      end
    end)
  end

  defp lock_source(id),
    do: Repo.one(from(s in SkillSource, where: s.id == ^id, lock: "FOR UPDATE"))

  @doc false
  def check_sync_token(nil, _token), do: {:error, :source_not_found}
  def check_sync_token(source, nil), do: {:ok, source}

  def check_sync_token(source, token) do
    if source.sync_metadata[@sync_token_key] == token,
      do: {:ok, source},
      else: {:error, :sync_superseded}
  end

  defp owned_skills(id) do
    from(s in Skill,
      where: s.source_kind == "github" and fragment("?->>'github_source_id'", s.meta) == ^id
    )
  end

  defp remove_missing(id, snapshot) do
    paths = Enum.map(snapshot, & &1.source_path)
    slugs = Enum.map(snapshot, & &1.slug)
    source_path = dynamic([s], fragment("?->>'github_source_path'", s.meta))

    missing =
      dynamic([s], ^source_path not in ^paths or (is_nil(^source_path) and s.slug not in ^slugs))

    owned_skills(id)
    |> where(^missing)
    |> Repo.delete_all()
  end

  @doc "List all entries at a single source commit without writing skills or sync state."
  def preview_sync(source), do: list_remote_skills(source)

  defp upsert_synced_skill(source, entry, token, unique_slug?) do
    hash =
      :crypto.hash(:sha256, entry[:content] || "")
      |> Base.encode16(case: :lower)

    slug = entry[:slug] || derive_slug(entry[:name])
    id = "github/#{slug}"

    attrs = %{
      id: id,
      slug: slug,
      name: entry[:name],
      description: entry[:description] || "",
      tags: entry[:tags] || [],
      category: entry[:category],
      content: entry[:content],
      content_hash: hash,
      version: entry[:version],
      license: entry[:license],
      homepage: entry[:homepage],
      author: entry[:author],
      meta:
        Map.merge(entry[:meta] || %{}, %{
          "github_source_id" => source.id,
          "github_source_path" => entry.source_path
        }),
      source_kind: "github",
      source_uri: source.url,
      source_rev: entry.source_rev
    }

    Backplane.Skills.Sources.GitHub.with_bundle(source, entry, fn bundle ->
      Backplane.Skills.Publication.publish_github(attrs, bundle, token, unique_slug?)
    end)
  end

  defp derive_slug(name) when is_binary(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "skill-#{:rand.uniform(99999)}"
      slug -> slug
    end
  end

  defp derive_slug(_), do: "skill-#{:rand.uniform(99999)}"
end
