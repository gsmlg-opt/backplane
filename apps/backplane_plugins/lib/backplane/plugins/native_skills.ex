defmodule Backplane.Plugins.NativeSkills do
  @moduledoc "Projects selected Codex skills while preserving their native documents and resources."

  alias Backplane.PluginProtocol.{Archive, Path, Skill}
  alias Backplane.PluginProtocol.Skill.Projection

  def extension, do: Projection.extension()

  def normalize(files, modes, source_to_portable)
      when is_map(files) and is_map(modes) and is_map(source_to_portable) do
    resources =
      files
      |> Enum.filter(fn {path, _bytes} ->
        match?(["skills", _, _], String.split(path, "/", parts: 3))
      end)
      |> Enum.group_by(fn {path, _bytes} ->
        path |> String.split("/", parts: 3) |> Enum.take(2) |> Enum.join("/")
      end)

    directories =
      files
      |> Map.keys()
      |> Enum.flat_map(&parent_directories/1)
      |> MapSet.new()

    {plans, provenance} =
      source_to_portable
      |> Enum.sort()
      |> Enum.reduce({[], []}, fn {source, document}, {plans, provenance} ->
        case plan(source, document, files, resources) do
          {:ok, plan} -> {[plan | plans], provenance}
          :error -> {plans, invalid_provenance(source, document, files) ++ provenance}
        end
      end)

    plans = Enum.reverse(plans)

    collisions =
      plans
      |> Enum.group_by(& &1.target)
      |> Enum.filter(fn {_target, members} -> length(members) > 1 end)
      |> MapSet.new(&elem(&1, 0))

    {files, modes, records} =
      Enum.reduce(plans, {files, modes, provenance}, fn plan, state ->
        cond do
          MapSet.member?(collisions, plan.target) ->
            reject(plan, state, "name_collision")

          destination_collision?(plan, files, resources) ->
            reject(plan, state, "destination_collision")

          backup_collision?(plan, files, directories) ->
            reject(plan, state, "backup_collision")

          plan.changed? ->
            case archive_error(plan, files) do
              nil -> project(plan, state)
              error -> reject(plan, state, error)
            end

          true ->
            state
        end
      end)

    index = if records == [], do: nil, else: %{"version" => 1, "skills" => Enum.reverse(records)}
    with :ok <- Path.validate_files(files), do: {:ok, files, modes, index}
  end

  defp invalid_provenance(source, document, files) do
    with {:ok, original} <- Map.fetch(files, source),
         true <- files[document] == original,
         {:error, %{field: field}} <- Skill.parse(document, original, %{}) do
      [
        %{
          "source" => source,
          "document" => document,
          "original" => source,
          "original_sha256" => Projection.digest(original),
          "invalid_field" => field
        }
      ]
    else
      _ -> []
    end
  end

  defp plan(source, document, files, resources) do
    with {:ok, original} <- Map.fetch(files, source),
         true <- files[document] == original,
         {:ok, metadata, body} <- Skill.frontmatter(original),
         true <- Skill.valid_name?(metadata["name"]),
         {:ok, projected, json_fields} <- metadata(metadata),
         {:ok, projected} <- tools(projected),
         target = "skills/" <> projected["name"] <> "/SKILL.md",
         {:ok, bytes} <- document(projected, metadata, original, body),
         {:ok, _skill} <- Skill.parse(target, bytes, %{}) do
      root = Elixir.Path.dirname(document)
      target_root = Elixir.Path.dirname(target)

      copies =
        for {path, resource} <-
              if(target == document, do: [], else: Map.get(resources, root, [])),
            into: %{},
            do: {target_root <> String.replace_prefix(path, root, ""), {path, resource}}

      {:ok,
       %{
         source: source,
         document: document,
         original: original,
         target: target,
         bytes: bytes,
         copies: copies,
         json_fields: json_fields,
         backup?: source == target and bytes != original,
         changed?: target != document or bytes != original
       }}
    else
      _ -> :error
    end
  end

  defp metadata(%{"metadata" => values} = data) when is_map(values) do
    if Enum.all?(values, fn {key, value} -> is_binary(key) and json_value?(value) end) do
      fields = for {key, value} <- values, not is_binary(value), do: key

      projected =
        Map.new(values, fn
          {key, value} when is_binary(value) -> {key, value}
          {key, value} -> {key, Formata.JSON.encode!(value)}
        end)

      {:ok, Map.put(data, "metadata", projected), Enum.sort(fields)}
    else
      :error
    end
  end

  defp metadata(%{"metadata" => _}), do: :error
  defp metadata(data), do: {:ok, data, []}

  defp tools(data) do
    case Map.fetch(data, "allowed-tools") do
      :error ->
        {:ok, data}

      {:ok, value} ->
        case Skill.portable_tools(value) do
          {:ok, tools} -> {:ok, Map.put(data, "allowed-tools", tools)}
          :error -> :error
        end
    end
  end

  defp document(metadata, metadata, original, _body), do: {:ok, original}

  defp document(projected, _metadata, _original, body) do
    with {:ok, yaml} <- Formata.encode(projected, :yaml) do
      yaml = if String.ends_with?(yaml, "\n"), do: yaml, else: yaml <> "\n"
      {:ok, "---\n" <> yaml <> "---\n" <> body}
    end
  end

  defp destination_collision?(%{target: path, document: path}, _files, _resources), do: false

  defp destination_collision?(plan, files, resources) do
    root = Elixir.Path.dirname(plan.target)

    Map.has_key?(files, root) or Map.has_key?(resources, root) or
      Enum.any?(plan.copies, fn {destination, _resource} ->
        not Path.safe?(destination) or ancestor_file?(destination, files)
      end)
  end

  defp backup_collision?(%{backup?: false}, _files, _directories), do: false

  defp backup_collision?(plan, files, directories) do
    path = Projection.backup_path(plan.source)

    not Path.safe?(path) or Map.has_key?(files, path) or MapSet.member?(directories, path) or
      ancestor_file?(path, files)
  end

  defp archive_error(plan, files) do
    cond do
      not Map.has_key?(files, plan.target) and not Archive.path_supported?(plan.target) ->
        "name_path_limit"

      plan.backup? and not Archive.path_supported?(Projection.backup_path(plan.source)) ->
        "backup_path_limit"

      Enum.any?(plan.copies, fn {destination, _resource} ->
        not Map.has_key?(files, destination) and not Archive.path_supported?(destination)
      end) ->
        "resource_path_limit"

      true ->
        nil
    end
  end

  defp ancestor_file?(path, files) do
    path |> parent_directories() |> Enum.any?(&Map.has_key?(files, &1))
  end

  defp parent_directories(path) do
    path
    |> String.split("/")
    |> Enum.drop(-1)
    |> Enum.scan(fn part, prefix -> prefix <> "/" <> part end)
  end

  defp reject(plan, {files, modes, records}, error) do
    record = plan |> record(plan.source) |> Map.put("error", error)
    {files, modes, [record | records]}
  end

  defp project(plan, {files, modes, records}) do
    {files, modes, original} = preserve(plan, files, modes)

    {files, modes} =
      Enum.reduce(plan.copies, {files, modes}, fn {destination, {source, bytes}},
                                                  {output, output_modes} ->
        {Map.put(output, destination, bytes),
         Map.put(output_modes, destination, Map.get(modes, source, 0o644))}
      end)

    files = Map.put(files, plan.target, plan.bytes)

    record =
      plan
      |> record(original)
      |> Map.merge(%{
        "portable" => plan.target,
        "portable_sha256" => Projection.digest(plan.bytes),
        "metadata_json_fields" => plan.json_fields
      })

    {files, modes, [record | records]}
  end

  defp preserve(%{backup?: true} = plan, files, modes) do
    path = Projection.backup_path(plan.source)

    {Map.put(files, path, plan.original),
     Map.put(modes, path, Map.get(modes, plan.source, 0o644)), path}
  end

  defp preserve(plan, files, modes), do: {files, modes, plan.source}

  defp record(plan, original) do
    %{
      "source" => plan.source,
      "document" => plan.document,
      "original" => original,
      "original_sha256" => Projection.digest(plan.original)
    }
  end

  defp json_value?(value) when is_map(value),
    do:
      not is_struct(value) and
        Enum.all?(value, fn {key, item} -> is_binary(key) and json_value?(item) end)

  defp json_value?(value) when is_list(value), do: Enum.all?(value, &json_value?/1)

  defp json_value?(value),
    do:
      is_binary(value) or is_integer(value) or is_float(value) or is_boolean(value) or
        is_nil(value)
end
