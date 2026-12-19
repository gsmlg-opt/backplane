defmodule Backplane.Skills do
  @moduledoc """
  Public context for archive-backed skills.
  """

  import Ecto.Query

  alias Backplane.Repo
  alias Backplane.SkillProtocol.Bundle
  alias Backplane.Skills.Archive
  alias Backplane.Skills.Blob
  alias Backplane.Skills.Export
  alias Backplane.Skills.Ingest
  alias Backplane.Skills.Publication
  alias Backplane.Skills.Registry
  alias Backplane.Skills.Revision
  alias Backplane.Skills.Skill
  alias Backplane.Skills.Search
  alias Backplane.Skills.WriteLock

  require Publication

  @doc "List enabled skills."
  @spec list(keyword()) :: [Skill.t()]
  def list(opts \\ []) do
    include_disabled? = Keyword.get(opts, :include_disabled, false)

    Skill
    |> maybe_enabled_filter(include_disabled?)
    |> order_by([s], asc: s.name)
    |> Repo.all()
  end

  @doc "Search enabled skills."
  @spec search(String.t(), keyword()) :: [map()]
  def search(query, opts \\ []) do
    Search.query(query, opts)
  end

  @doc "Search enabled skills with offset pagination."
  @spec search_page(String.t(), keyword()) :: %{
          results: [map()],
          limit: pos_integer(),
          offset: non_neg_integer(),
          next_offset: non_neg_integer() | nil
        }
  def search_page(query, opts \\ []) do
    Search.query_page(query, opts)
  end

  @doc "Fetch a skill by ID. Set `:include_invocation_policy` to load the current frontmatter restriction."
  @spec get(String.t(), keyword()) :: {:ok, Skill.t()} | {:error, :not_found}
  def get(id, opts \\ []) when is_binary(id) do
    metadata = %{action: "get", skill_id: id}

    :telemetry.span([:backplane, :skills, :access], metadata, fn ->
      result =
        case Repo.get(maybe_select_invocation_policy(Skill, opts), id) do
          nil -> {:error, :not_found}
          skill -> {:ok, skill}
        end

      status =
        case result do
          {:ok, skill} -> %{status: :ok, slug: skill.slug}
          {:error, :not_found} -> %{status: :not_found}
        end

      {result, Map.merge(metadata, status)}
    end)
  end

  @doc "Fetch a skill by slug."
  @spec get_by_slug(String.t()) :: {:ok, Skill.t()} | {:error, :not_found}
  def get_by_slug(slug) when is_binary(slug) do
    case Repo.get_by(Skill, slug: slug) do
      nil -> {:error, :not_found}
      skill -> {:ok, skill}
    end
  end

  @doc "Delete a skill by ID or struct."
  @spec delete(String.t() | Skill.t()) ::
          {:ok, Skill.t()} | {:error, :not_found | :upstream_skill_read_only | Ecto.Changeset.t()}
  def delete(skill, opts \\ [])

  def delete(%Skill{source_kind: "github"}, _opts), do: {:error, :upstream_skill_read_only}

  def delete(%Skill{} = skill, opts) do
    case delete_record(skill, opts) do
      {:ok, _deleted} = result ->
        Registry.refresh()
        result

      error ->
        error
    end
  end

  def delete(id, opts) when is_binary(id) do
    with {:ok, skill} <- get(id) do
      delete(skill, opts)
    end
  end

  @doc "Delete selected skills and return only the records that were deleted."
  @spec delete_many([String.t()]) :: [Skill.t()]
  def delete_many(ids) when is_list(ids) do
    skills = Skill |> where([s], s.id in ^ids) |> locally_managed() |> Repo.all()
    deleted = for skill <- skills, {:ok, record} <- [delete_record(skill, [])], do: record

    if deleted != [], do: Registry.refresh()
    deleted
  end

  defp delete_record(skill, _opts) do
    metadata = %{action: "delete", skill_id: skill.id, slug: skill.slug}

    :telemetry.span([:backplane, :skills, :access], metadata, fn ->
      result =
        Repo.transact(fn ->
          with {:ok, current} <- WriteLock.current(skill) do
            Repo.delete(current, stale_error_field: :id)
          end
        end)

      status =
        case result do
          {:ok, _} -> %{status: :ok}
          {:error, reason} -> %{status: :error, error: inspect(reason)}
        end

      {result, Map.merge(metadata, status)}
    end)
  end

  @doc "Update an existing skill."
  @spec update(Skill.t(), map()) ::
          {:ok, Skill.t()} | {:error, :upstream_skill_read_only | Ecto.Changeset.t()}
  def update(%Skill{source_kind: "github"}, _attrs), do: {:error, :upstream_skill_read_only}

  def update(%Skill{} = skill, attrs) do
    metadata = %{action: "update", skill_id: skill.id, slug: skill.slug}

    :telemetry.span([:backplane, :skills, :access], metadata, fn ->
      result =
        update_record(skill, attrs)
        |> case do
          {:ok, updated} ->
            Registry.refresh()
            {:ok, updated}

          {:error, changeset} ->
            {:error, changeset}
        end

      status =
        case result do
          {:ok, _} -> %{status: :ok}
          {:error, reason} -> %{status: :error, error: inspect(reason)}
        end

      {result, Map.merge(metadata, status)}
    end)
  end

  defp update_record(%Skill{source_kind: "database"} = skill, attrs),
    do: Backplane.Skills.Sources.Database.update_current(skill, attrs)

  defp update_record(skill, attrs) do
    Repo.transact(fn ->
      with {:ok, current} <- WriteLock.current(skill) do
        current |> Skill.update_changeset(attrs) |> Repo.update()
      end
    end)
  end

  @doc "Ingest an archive-backed skill."
  @spec ingest_archive(term(), map() | keyword()) :: {:ok, Skill.t()} | {:error, term()}
  def ingest_archive(archive, opts) do
    metadata = %{action: "ingest"}

    :telemetry.span([:backplane, :skills, :access], metadata, fn ->
      result = Ingest.ingest(archive, opts)

      status =
        case result do
          {:ok, skill} -> %{status: :ok, skill_id: skill.id, slug: skill.slug}
          {:error, reason} -> %{status: :error, error: inspect(reason)}
        end

      {result, Map.merge(metadata, status)}
    end)
  end

  @doc "Stream a skill archive."
  @spec archive_stream(String.t() | Skill.t()) :: {:ok, Enumerable.t()} | {:error, term()}
  def archive_stream(%Skill{archive_ref: archive_ref} = skill) when is_binary(archive_ref) do
    metadata = %{action: "archive_stream", skill_id: skill.id, slug: skill.slug}

    :telemetry.span([:backplane, :skills, :access], metadata, fn ->
      result = Blob.get(archive_ref)

      status =
        case result do
          {:ok, _} -> %{status: :ok}
          {:error, reason} -> %{status: :error, error: inspect(reason)}
        end

      {result, Map.merge(metadata, status)}
    end)
  end

  def archive_stream(%Skill{}), do: {:error, :not_found}

  def archive_stream(skill_id_or_slug) when is_binary(skill_id_or_slug) do
    with {:ok, skill} <- get_by_slug_or_id(skill_id_or_slug) do
      archive_stream(skill)
    end
  end

  @doc "List files contained in a stored skill archive."
  @spec archive_files(String.t() | Skill.t()) :: {:ok, [String.t()]} | {:error, term()}
  def archive_files(skill_or_id) do
    with_local_archive(skill_or_id, fn path ->
      with {:ok, inspected} <- Archive.inspect(path), do: {:ok, inspected.files}
    end)
  end

  @doc "Read the validated document and relative files from the stored skill archive."
  @spec inspect_bundle(Skill.t()) :: {:ok, Bundle.t()} | {:error, term()}
  def inspect_bundle(%Skill{} = skill) do
    with_local_archive(skill, fn path ->
      Bundle.inspect(path, validation_profile: :legacy, validate_directory_name: false)
    end)
  end

  defp with_local_archive(skill_or_id, callback) do
    with {:ok, stream} <- archive_stream(skill_or_id),
         {:ok, path} <- write_stream_to_temp(stream) do
      try do
        callback.(path)
      after
        File.rm(path)
      end
    end
  end

  @doc """
  Export archive-backed skills into a collection archive.

  Options:

    * `:path` - destination tar.gz path. Defaults to a temporary file.
  """
  @spec export(keyword() | map() | String.t()) ::
          {:ok, Export.export_result()} | {:error, term()}
  def export(opts \\ [])
  def export(opts) when is_list(opts) or is_map(opts), do: Export.export(opts)
  def export(legacy_skill_id) when is_binary(legacy_skill_id), do: {:error, :not_implemented}

  @doc """
  Import archive-backed skills from a collection archive path or upload.

  Every `archives/<slug>.tar.gz` entry is passed to archive ingest unchanged.
  """
  @spec import(String.t() | %{path: String.t()}, keyword() | map()) ::
          {:ok, Export.import_result()} | {:error, term()}
  def import(collection, opts \\ [])

  def import(path, opts) when is_binary(path) do
    if File.regular?(path) do
      Export.import(path, opts)
    else
      {:error, :not_implemented}
    end
  end

  def import(collection, opts), do: Export.import(collection, opts)

  defp maybe_enabled_filter(query, true), do: query
  defp maybe_enabled_filter(query, false), do: where(query, [s], s.enabled == true)

  # ── Stats & Helpers ───────────────────────────────────────────────────────

  @doc "List all skills (including disabled), with optional filters."
  @spec list_all(keyword()) :: [Skill.t()]
  def list_all(opts \\ []) do
    source_kind = Keyword.get(opts, :source_kind)
    category = Keyword.get(opts, :category)

    Skill
    |> maybe_select_invocation_policy(opts)
    |> maybe_source_kind_filter(source_kind)
    |> maybe_category_filter(category)
    |> order_by([s], asc: s.name)
    |> Repo.all()
  end

  @doc "Paginated skill list with filters."
  @spec paginated_list(keyword()) :: %{skills: [Skill.t()], total: non_neg_integer()}
  def paginated_list(opts \\ []) do
    page = max(Keyword.get(opts, :page, 1), 1)
    per_page = Keyword.get(opts, :per_page, 20)
    q = Keyword.get(opts, :q, "")
    source_kind = Keyword.get(opts, :source_kind)
    upstream_id = Keyword.get(opts, :upstream_id)
    category = Keyword.get(opts, :category)
    tag = Keyword.get(opts, :tag)
    include_disabled? = Keyword.get(opts, :include_disabled, false)

    base =
      Skill
      |> maybe_enabled_filter(include_disabled?)
      |> maybe_status_filter(Keyword.get(opts, :statuses, []))
      |> maybe_source_kind_filter(source_kind)
      |> maybe_upstream_filter(upstream_id)
      |> maybe_category_filter(category)
      |> maybe_tag_filter(tag)
      |> maybe_text_filter(q)
      |> maybe_size_filter(Keyword.get(opts, :size_filter))
      |> then(fn query ->
        Enum.reduce(Keyword.get(opts, :size_filters, []), query, &maybe_size_filter(&2, &1))
      end)

    total = Repo.aggregate(base, :count, :id)

    skills =
      base
      |> maybe_select_invocation_policy(opts)
      |> browse_order(Keyword.get(opts, :sorting, []))
      |> offset(^((page - 1) * per_page))
      |> limit(^per_page)
      |> Repo.all()

    %{skills: skills, total: total}
  end

  defp browse_order(query, []), do: order_by(query, [s], asc: s.name, asc: s.id)

  defp browse_order(query, rules) do
    rules
    |> Enum.reduce(query, fn
      %{"columnId" => "name", "direction" => direction}, query ->
        order_by(query, [s], [
          {^browse_direction(direction),
           fragment("normalize(lower(normalize(?, NFKC)), NFKC) COLLATE \"C\"", s.name)}
        ])

      %{"columnId" => "size_bytes", "direction" => direction}, query ->
        order_by(query, [s], [{^browse_direction(direction), s.size_bytes}])

      _, query ->
        query
    end)
    |> order_by([s], asc: s.id)
  end

  defp browse_direction("desc"), do: :desc_nulls_first
  defp browse_direction(_), do: :asc_nulls_last

  defp maybe_size_filter(query, bytes) when is_integer(bytes),
    do: where(query, [s], s.size_bytes == ^bytes)

  defp maybe_size_filter(query, [min_bytes, max_bytes]) do
    query =
      if is_integer(min_bytes), do: where(query, [s], s.size_bytes >= ^min_bytes), else: query

    if is_integer(max_bytes), do: where(query, [s], s.size_bytes <= ^max_bytes), else: query
  end

  defp maybe_size_filter(query, %{"operator" => op, "value" => bytes}) when is_integer(bytes) do
    case op do
      "eq" -> where(query, [s], s.size_bytes == ^bytes)
      "gt" -> where(query, [s], s.size_bytes > ^bytes)
      "gte" -> where(query, [s], s.size_bytes >= ^bytes)
      "lt" -> where(query, [s], s.size_bytes < ^bytes)
      "lte" -> where(query, [s], s.size_bytes <= ^bytes)
      _ -> query
    end
  end

  defp maybe_size_filter(query, %{"operator" => "range", "value" => [_, _] = range}),
    do: maybe_size_filter(query, range)

  defp maybe_size_filter(query, _), do: query

  defp maybe_select_invocation_policy(query, opts) do
    if Keyword.get(opts, :include_invocation_policy, false) do
      from(s in query,
        left_join: r in Revision,
        on: r.skill_id == s.id and r.revision == s.current_revision,
        select_merge: %{disable_model_invocation: Publication.disable_model_invocation(s, r)}
      )
    else
      query
    end
  end

  @doc "Total skill count."
  @spec count(keyword()) :: non_neg_integer()
  def count(opts \\ []) do
    include_disabled? = Keyword.get(opts, :include_disabled, false)

    Skill
    |> maybe_enabled_filter(include_disabled?)
    |> Repo.aggregate(:count, :id)
  end

  @doc "List IDs and saved always-return selections across the entire skill library."
  @spec always_return_selections() :: [{String.t(), boolean()}]
  def always_return_selections do
    Repo.all(from(s in Skill, select: {s.id, s.always_return}))
  end

  @doc "Save only the changed always-return selections, in one transaction."
  def set_always_return(changes) when is_map(changes) do
    changed = Map.keys(changes)
    selected = for {id, true} <- changes, do: id

    from(s in Skill, where: s.id in ^changed, update: [set: [always_return: s.id in ^selected]])
    |> locked_update([])

    {:ok, :saved}
  end

  @doc "Count skills grouped by source_kind."
  @spec count_by_source_kind() :: %{String.t() => non_neg_integer()}
  def count_by_source_kind do
    Skill
    |> group_by([s], s.source_kind)
    |> select([s], {s.source_kind, count(s.id)})
    |> Repo.all()
    |> Enum.into(%{})
  end

  @doc "Count skills grouped by category."
  @spec count_by_category() :: %{String.t() => non_neg_integer()}
  def count_by_category do
    Skill
    |> where([s], not is_nil(s.category) and s.category != "")
    |> group_by([s], s.category)
    |> select([s], {s.category, count(s.id)})
    |> Repo.all()
    |> Enum.into(%{})
  end

  @doc "List all unique tags across skills."
  @spec list_tags() :: [%{tag: String.t(), count: non_neg_integer(), editable?: boolean()}]
  def list_tags do
    Skill
    |> select([s], {s.tags, fragment("? IS DISTINCT FROM 'github'", s.source_kind)})
    |> Repo.all()
    |> Enum.flat_map(fn {tags, editable?} -> Enum.map(tags, &{&1, editable?}) end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {tag, flags} ->
      %{tag: tag, count: length(flags), editable?: Enum.any?(flags)}
    end)
    |> Enum.sort_by(& &1.count, :desc)
  end

  @doc "List all unique categories across skills."
  @spec list_categories() :: [
          %{category: String.t(), count: non_neg_integer(), editable?: boolean()}
        ]
  def list_categories do
    Skill
    |> where([s], not is_nil(s.category) and s.category != "")
    |> group_by([s], s.category)
    |> select([s], %{
      category: s.category,
      count: count(s.id),
      editable?: fragment("bool_or(? IS DISTINCT FROM 'github')", s.source_kind)
    })
    |> order_by([s], desc: count(s.id))
    |> Repo.all()
  end

  @doc "Bulk update tags for a list of skill IDs."
  @spec bulk_update_tags([String.t()], [String.t()]) :: {non_neg_integer(), nil}
  def bulk_update_tags(skill_ids, tags) when is_list(skill_ids) and is_list(tags) do
    from(s in Skill, where: s.id in ^skill_ids)
    |> locally_managed()
    |> locked_update(
      set: [
        tags: tags,
        publication_status: "pending",
        publication_diagnostic: %{"code" => "publication_pending"},
        updated_at: DateTime.utc_now()
      ]
    )
  end

  @doc "Bulk update category for a list of skill IDs."
  @spec bulk_update_category([String.t()], String.t() | nil) :: {non_neg_integer(), nil}
  def bulk_update_category(skill_ids, category) when is_list(skill_ids) do
    from(s in Skill, where: s.id in ^skill_ids)
    |> locally_managed()
    |> locked_update(set: [category: category, updated_at: DateTime.utc_now()])
  end

  @doc "Rename a tag across all skills that have it."
  @spec rename_tag(String.t(), String.t()) :: :ok
  def rename_tag(old_tag, new_tag) do
    skills =
      Skill
      |> where([s], ^old_tag in s.tags)
      |> locally_managed()
      |> Repo.all()

    Enum.each(skills, fn skill ->
      new_tags =
        skill.tags
        |> Enum.map(fn t -> if t == old_tag, do: new_tag, else: t end)
        |> Enum.uniq()

      update_record(skill, %{tags: new_tags})
    end)

    :ok
  end

  @doc "Remove a tag from all skills."
  @spec delete_tag(String.t()) :: :ok
  def delete_tag(tag) do
    skills =
      Skill
      |> where([s], ^tag in s.tags)
      |> locally_managed()
      |> Repo.all()

    Enum.each(skills, fn skill ->
      new_tags = Enum.reject(skill.tags, &(&1 == tag))

      update_record(skill, %{tags: new_tags})
    end)

    :ok
  end

  @doc "Rename a category across all skills."
  @spec rename_category(String.t(), String.t()) :: {non_neg_integer(), nil}
  def rename_category(old_category, new_category) do
    from(s in Skill, where: s.category == ^old_category)
    |> locally_managed()
    |> locked_update(set: [category: new_category, updated_at: DateTime.utc_now()])
  end

  @doc "Delete a category (set to nil) across all skills."
  @spec delete_category(String.t()) :: {non_neg_integer(), nil}
  def delete_category(category) do
    from(s in Skill, where: s.category == ^category)
    |> locally_managed()
    |> locked_update(set: [category: nil, updated_at: DateTime.utc_now()])
  end

  @doc "List recent skills by updated_at."
  @spec recent(non_neg_integer()) :: [Skill.t()]
  def recent(limit \\ 5) do
    Skill
    |> order_by([s], desc: s.updated_at)
    |> limit(^limit)
    |> Repo.all()
  end

  defp locally_managed(query),
    do: where(query, [s], fragment("? IS DISTINCT FROM 'github'", s.source_kind))

  defp maybe_status_filter(query, []), do: query

  defp maybe_status_filter(query, statuses) do
    include_disabled = "disabled" in statuses

    where(
      query,
      [s],
      (s.enabled and s.publication_status in ^statuses) or (not s.enabled and ^include_disabled)
    )
  end

  defp maybe_source_kind_filter(query, value) when value in [nil, "", []], do: query

  defp maybe_source_kind_filter(query, sources) when is_list(sources) do
    kinds = for kind when is_binary(kind) <- sources, do: kind
    upstream_ids = for {:upstream, id} <- sources, do: id

    where(
      query,
      [s],
      s.source_kind in ^kinds or
        (s.source_kind == "github" and fragment("?->>'github_source_id'", s.meta) in ^upstream_ids)
    )
  end

  defp maybe_source_kind_filter(query, kind), do: where(query, [s], s.source_kind == ^kind)

  defp maybe_upstream_filter(query, nil), do: query

  defp maybe_upstream_filter(query, id) do
    where(
      query,
      [s],
      s.source_kind == "github" and fragment("?->>'github_source_id'", s.meta) == ^id
    )
  end

  defp maybe_category_filter(query, value) when value in [nil, "", []], do: query

  defp maybe_category_filter(query, categories),
    do: where(query, [s], s.category in ^List.wrap(categories))

  defp maybe_tag_filter(query, value) when value in [nil, "", []], do: query

  defp maybe_tag_filter(query, tags) do
    where(
      query,
      [s],
      fragment("? && ?::text[]", s.tags, type(^List.wrap(tags), {:array, :string}))
    )
  end

  defp maybe_text_filter(query, nil), do: query
  defp maybe_text_filter(query, ""), do: query

  defp maybe_text_filter(query, q) do
    sanitized = q |> String.replace(<<0>>, "") |> String.slice(0, 500)
    where(query, [s], fragment("search_vector @@ plainto_tsquery('english', ?)", ^sanitized))
  end

  defp get_by_slug_or_id(value) do
    case get_by_slug(value) do
      {:ok, skill} -> {:ok, skill}
      {:error, :not_found} -> get(value)
    end
  end

  defp write_stream_to_temp(stream) do
    path =
      Path.join(
        System.tmp_dir!(),
        "backplane-skill-archive-#{System.unique_integer([:positive])}.tar.gz"
      )

    case File.open(path, [:write, :binary], fn io ->
           Enum.each(stream, &IO.binwrite(io, &1))
         end) do
      {:ok, :ok} -> {:ok, path}
      {:error, reason} -> {:error, reason}
    end
  end

  defp locked_update(query, changes) do
    {:ok, result} =
      Repo.transact(fn ->
        rows =
          query
          |> exclude(:update)
          |> select([s], map(s, [:id, :slug, :source_kind, :meta]))
          |> Repo.all()

        rows
        |> Enum.filter(&(&1.source_kind == "github"))
        |> Enum.map(& &1.meta["github_source_id"])
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.sort()
        |> Enum.each(&WriteLock.source/1)

        WriteLock.skills(rows)
        ids = Enum.map(rows, & &1.id)
        {:ok, query |> where([s], s.id in ^ids) |> Repo.update_all(changes)}
      end)

    result
  end
end
