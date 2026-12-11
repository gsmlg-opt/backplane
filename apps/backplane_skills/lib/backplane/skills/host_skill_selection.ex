defmodule Backplane.Skills.HostSkillSelection do
  @moduledoc "Per-host selection of installable skills."

  import Ecto.Query

  alias Backplane.Repo
  alias Backplane.Skills.{AgentManage, Host, HostAssignment, Publication, Revision, Skill}

  require Publication

  @default_targets ["agents"]
  @default_directory "~/.agents/skills"

  def default_directory, do: @default_directory

  def settings(%Host{skill_selection: selection}) do
    selection = selection || %{}

    Map.merge(
      %{"mode" => "all", "tags" => [], "categories" => [], "include" => [], "exclude" => []},
      Map.delete(selection, "directory")
    )
    |> Map.put("directories", directories(selection))
  end

  def put(%Host{} = host, %{"mode" => mode} = selection) when mode in ["all", "selected"] do
    fields = Map.take(selection, ["tags", "categories", "include", "exclude"])

    paths =
      if Map.has_key?(selection, "directories") or Map.has_key?(selection, "directory"),
        do: directories(selection),
        else: settings(host)["directories"]

    with {:ok, paths} <- normalize_directories(paths),
         true <-
           Enum.all?(fields, fn {_key, value} ->
             is_list(value) and Enum.all?(value, &is_binary/1)
           end) do
      selection =
        fields
        |> Map.new(fn {key, values} -> {key, Enum.uniq(values)} end)
        |> Map.put("mode", mode)
        |> Map.put("directories", paths)

      with {:ok, saved} <-
             host |> Ecto.Changeset.change(skill_selection: selection) |> Repo.update() do
        AgentManage.ensure_agent(saved.id)
        {:ok, saved}
      end
    else
      false -> {:error, :invalid_selection}
      {:error, _reason} = error -> error
    end
  end

  def put(_host, _selection), do: {:error, :invalid_selection}

  defp directories(%{"directories" => paths}), do: paths
  defp directories(%{"directory" => path}) when is_binary(path) and path != "", do: [path]
  defp directories(_selection), do: [@default_directory]

  defp normalize_directories(paths) when is_list(paths) and length(paths) <= 50 do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, acc} ->
      case normalize_directory(path) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, paths} -> {:ok, paths |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp normalize_directories(_paths), do: {:error, :invalid_directory}

  defp normalize_directory(directory)
       when is_binary(directory) and byte_size(directory) <= 1024 do
    directory = String.trim(directory)

    if String.valid?(directory) and String.starts_with?(directory, ["/", "~/"]) and
         not String.contains?(directory, ["\0", "\r", "\n"]) and
         Enum.any?(String.split(directory, "/", trim: true), &(&1 not in [".", "~"])) and
         ".." not in String.split(directory, "/") do
      {:ok, directory}
    else
      {:error, :invalid_directory}
    end
  end

  defp normalize_directory(_directory), do: {:error, :invalid_directory}

  def selected?(%{"mode" => "all"}, _skill), do: true

  def selected?(settings, skill) do
    skill.id not in settings["exclude"] and
      (skill.id in settings["include"] or skill.category in settings["categories"] or
         Enum.any?(skill.tags || [], &(&1 in settings["tags"])))
  end

  def toggle(settings, skill) do
    selected = selected?(settings, skill)

    settings
    |> Map.update!("include", &List.delete(&1, skill.id))
    |> Map.update!("exclude", &List.delete(&1, skill.id))
    |> then(fn base ->
      cond do
        selected == selected?(base, skill) and selected ->
          Map.update!(base, "exclude", &[skill.id | &1])

        selected == selected?(base, skill) ->
          Map.update!(base, "include", &[skill.id | &1])

        true ->
          base
      end
    end)
  end

  def catalog(%Host{} = host, query, page, per_page, inventory_filter \\ nil) do
    base = filter_inventory(available(host), inventory_filter)

    base =
      if query == "" do
        base
      else
        pattern = "%" <> String.replace(query, ["\\", "%", "_"], &("\\" <> &1)) <> "%"
        from([skill: s] in base, where: ilike(s.name, ^pattern) or ilike(s.slug, ^pattern))
      end

    total = Repo.aggregate(base, :count, :id)

    skills =
      base
      |> order_by([skill: s], [s.name, s.id])
      |> offset(^((page - 1) * per_page))
      |> limit(^per_page)
      |> select([skill: s], map(s, [:id, :name, :slug, :tags, :category]))
      |> select_merge([skill: s, revision: r], %{
        disable_model_invocation: Publication.disable_model_invocation(s, r)
      })
      |> Repo.all()

    %{skills: skills, total: total}
  end

  defp filter_inventory(query, nil), do: query

  defp filter_inventory(query, %{slugs: slugs, present?: present?, unreported?: unreported?}) do
    where(
      query,
      [skill: s],
      (^present? and s.slug in ^slugs) or (^unreported? and s.slug not in ^slugs)
    )
  end

  def deployments(%Host{} = host) do
    host |> deployment_query() |> order_by([skill: s], s.slug) |> Repo.all()
  end

  def selected_count(%Host{} = host, selection) do
    host |> available() |> apply_selection(selection) |> Repo.aggregate(:count, :id)
  end

  def deployment(%Host{} = host, id_or_slug) do
    query = deployment_query(host)

    Repo.one(from([skill: s] in query, where: s.id == ^id_or_slug)) ||
      Repo.one(from([skill: s] in query, where: s.slug == ^id_or_slug))
  end

  defp available(host) do
    from(s in Skill,
      as: :skill,
      left_join: a in HostAssignment,
      as: :assignment,
      on: a.skill_id == s.id and a.host_id == ^host.id,
      left_join: r in Revision,
      as: :revision,
      on: r.skill_id == s.id and r.revision == s.current_revision,
      where: s.enabled and (is_nil(a.id) or a.enabled),
      where:
        not is_nil(r.blob_ref) or
          (s.source_kind == "archive" and not is_nil(s.archive_ref))
    )
  end

  defp deployment_query(host) do
    host
    |> available()
    |> apply_selection(settings(host))
    |> select([skill: s, assignment: a, revision: r], %{
      id: s.id,
      slug: s.slug,
      name: s.name,
      version: s.version,
      checksum: coalesce(r.artifact_digest, s.content_hash),
      blob_ref: coalesce(r.blob_ref, s.archive_ref),
      targets: coalesce(a.targets, type(^@default_targets, {:array, :string}))
    })
  end

  defp apply_selection(query, %{"mode" => "all"}), do: query

  defp apply_selection(query, settings) do
    %{"tags" => tags, "categories" => categories, "include" => include, "exclude" => exclude} =
      settings

    from([skill: s] in query,
      where: s.id not in ^exclude,
      where:
        s.id in ^include or s.category in ^categories or
          fragment("? && ?::text[]", s.tags, type(^tags, {:array, :string}))
    )
  end
end
