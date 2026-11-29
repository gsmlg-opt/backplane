defmodule Backplane.Skills.Registry do
  @moduledoc """
  ETS-backed skills registry. Mirrors the skills table for fast reads.
  Rebuilt on boot from PostgreSQL.
  """

  use GenServer

  require Logger
  import Ecto.Query

  alias Backplane.Repo
  alias Backplane.Skills.{Publication, Revision, Skill}

  require Publication

  @table :backplane_skills

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    {:ok, %{}, {:continue, :refresh}}
  end

  @impl true
  def handle_continue(:refresh, state) do
    case safe_refresh() do
      :ok ->
        {:noreply, state}

      {:error, reason} ->
        Logger.warning(
          "Skills registry initial refresh failed: #{inspect(reason)}, retrying in 5s"
        )

        Process.send_after(self(), :retry_refresh, 5_000)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:retry_refresh, state) do
    case safe_refresh() do
      :ok ->
        {:noreply, state}

      {:error, reason} ->
        Logger.warning("Skills registry refresh retry failed: #{inspect(reason)}, retrying in 5s")
        Process.send_after(self(), :retry_refresh, 5_000)
        {:noreply, state}
    end
  end

  defp safe_refresh do
    refresh()
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc "List all skills, optionally filtering by tags."
  @spec list(keyword()) :: [map()]
  def list(opts \\ []) do
    tags_filter = Keyword.get(opts, :tags, [])

    @table
    |> :ets.tab2list()
    |> Enum.map(fn {_id, entry} -> entry end)
    |> maybe_filter_tags(tags_filter)
    |> Enum.map(&to_result/1)
  end

  @doc "Search model-visible skills by relevance. Pass `include_manual: true` to include manually invoked skills in a management search."
  @spec search(String.t(), keyword()) :: [map()]
  def search(query, opts \\ []) do
    limit = Keyword.get(opts, :limit, 10)
    include_manual? = Keyword.get(opts, :include_manual, false)
    terms = query |> String.downcase() |> String.split(~r/\s+/, trim: true)

    @table
    |> :ets.tab2list()
    |> Enum.reject(fn {_id, entry} ->
      not include_manual? and Map.get(entry, :disable_model_invocation, false)
    end)
    |> Enum.map(fn {_id, entry} -> {entry, score_skill(entry, terms)} end)
    |> Enum.filter(fn {_entry, score} -> score > 0 end)
    |> Enum.sort_by(fn {_entry, score} -> score end, :desc)
    |> Enum.take(limit)
    |> Enum.map(fn {entry, _score} -> to_result(entry) end)
  end

  defp score_skill(entry, terms) do
    name_down = String.downcase(entry.name)
    desc_down = String.downcase(entry.description || "")
    tags_down = Enum.map(entry.tags || [], &String.downcase/1)

    Enum.reduce(terms, 0, fn term, acc ->
      name_score = if String.contains?(name_down, term), do: 3, else: 0
      tag_score = if Enum.any?(tags_down, &String.contains?(&1, term)), do: 2, else: 0
      desc_score = if String.contains?(desc_down, term), do: 1, else: 0
      acc + name_score + tag_score + desc_score
    end)
  end

  @doc "Fetch a single skill by ID."
  @spec fetch(String.t()) :: {:ok, map()} | {:error, :not_found}
  def fetch(skill_id) do
    case :ets.lookup(@table, skill_id) do
      [{^skill_id, entry}] -> {:ok, entry}
      [] -> {:error, :not_found}
    end
  end

  @doc "Return the total number of skills in the registry."
  @spec count() :: non_neg_integer()
  def count do
    :ets.info(@table, :size)
  end

  @doc "Reload the ETS table from the database."
  @spec refresh() :: :ok
  def refresh do
    skills =
      Repo.all(
        from s in Skill,
          left_join: r in Revision,
          on: r.skill_id == s.id and r.revision == s.current_revision,
          where: s.enabled,
          select: {s, Publication.disable_model_invocation(s, r)}
      )

    rows =
      Enum.map(skills, fn {skill, disable_model_invocation} ->
        {skill.id,
         %{
           id: skill.id,
           disable_model_invocation: disable_model_invocation,
           slug: skill.slug,
           name: skill.name,
           description: skill.description,
           tags: skill.tags,
           category: skill.category,
           content: skill.content,
           content_hash: skill.content_hash,
           version: skill.version,
           license: skill.license,
           homepage: skill.homepage,
           author: skill.author,
           meta: skill.meta,
           archive_ref: skill.archive_ref,
           size_bytes: skill.size_bytes,
           file_count: skill.file_count,
           source_kind: skill.source_kind,
           source_uri: skill.source_uri,
           source_rev: skill.source_rev
         }}
      end)

    # Insert first, then remove stale keys — avoids an empty-table window
    # where concurrent readers would see zero skills
    new_ids = MapSet.new(rows, fn {id, _} -> id end)
    :ets.insert(@table, rows)

    @table
    |> :ets.tab2list()
    |> Enum.each(fn {id, _} ->
      unless MapSet.member?(new_ids, id), do: :ets.delete(@table, id)
    end)

    :ok
  end

  defp maybe_filter_tags(entries, []), do: entries

  defp maybe_filter_tags(entries, tags) do
    tag_set = MapSet.new(tags)

    Enum.filter(entries, fn entry ->
      entry_tags = Map.get(entry, :tags, []) |> MapSet.new()
      MapSet.subset?(tag_set, entry_tags)
    end)
  end

  defp to_result(entry) do
    %{
      id: entry.id,
      slug: entry.slug,
      name: entry.name,
      description: entry.description,
      tags: entry.tags,
      category: entry[:category],
      version: entry.version,
      license: entry.license,
      homepage: entry.homepage,
      content_hash: entry.content_hash,
      archive_ref: entry.archive_ref,
      size_bytes: entry.size_bytes,
      file_count: entry.file_count
    }
  end
end
