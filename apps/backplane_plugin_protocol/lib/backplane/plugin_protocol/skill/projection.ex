defmodule Backplane.PluginProtocol.Skill.Projection do
  @moduledoc false

  alias Backplane.PluginProtocol.{Path, Skill}

  @extension "org.backplane.native-skills"
  @common ~w(source document original original_sha256)
  @success ~w(portable portable_sha256 metadata_json_fields)
  @fields ~w(frontmatter name description license compatibility allowed-tools metadata disable-model-invocation user-invocable)
  @errors %{
    "name_collision" =>
      {:native_skill_name_collision, "name", "native skills declare the same portable identity"},
    "destination_collision" =>
      {:native_skill_destination_collision, "resources",
       "portable skill resources collide with existing files"},
    "backup_collision" =>
      {:native_skill_backup_collision, "content",
       "native skill preservation path is already occupied"},
    "name_path_limit" =>
      {:native_skill_archive_path_limit, "name",
       "native skill identity cannot be represented by portable archive paths"},
    "backup_path_limit" =>
      {:native_skill_archive_path_limit, "content",
       "native skill preservation path exceeds portable archive limits"},
    "resource_path_limit" =>
      {:native_skill_archive_path_limit, "resources",
       "projected native skill resources exceed portable archive path limits"}
  }

  def extension, do: @extension
  def backup_path(source), do: ".backplane/native/" <> source
  def digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  def read(manifest, files) do
    case Map.get(manifest, "extensions") do
      extensions when is_map(extensions) ->
        case Map.fetch(extensions, @extension) do
          :error -> {MapSet.new(), []}
          {:ok, index} -> read_index(index, files)
        end

      _ ->
        {MapSet.new(), []}
    end
  end

  defp read_index(%{"version" => 1, "skills" => records} = index, files)
       when map_size(index) == 2 and is_list(records) and length(records) <= 10_000 do
    if unique_records?(records) do
      records
      |> Enum.reduce({MapSet.new(), []}, fn record, {ignored, diagnostics} ->
        case read_record(record, files) do
          {:ok, nil, []} -> {ignored, diagnostics}
          {:ok, path, []} -> {MapSet.put(ignored, path), diagnostics}
          {:ok, path, [diagnostic]} -> {MapSet.put(ignored, path), [diagnostic | diagnostics]}
          :error -> {ignored, [invalid_index() | diagnostics]}
        end
      end)
      |> then(fn {ignored, diagnostics} -> {ignored, Enum.reverse(diagnostics)} end)
    else
      {MapSet.new(), [invalid_index()]}
    end
  end

  defp read_index(_, _files), do: {MapSet.new(), [invalid_index()]}

  defp read_record(record, files) when is_map(record) do
    with true <- Enum.all?(@common, &is_binary(record[&1])),
         true <- Path.safe?(record["source"]) and portable_path?(record["document"]),
         true <- record["original"] in [record["source"], backup_path(record["source"])],
         {:ok, original} <- Map.fetch(files, record["original"]),
         true <- record["original_sha256"] == digest(original) do
      read_outcome(record, files, original)
    else
      _ -> :error
    end
  end

  defp read_record(_, _files), do: :error

  defp read_outcome(%{"error" => error} = record, files, original) do
    with true <- Enum.sort(Map.keys(record)) == Enum.sort(@common ++ ["error"]),
         {code, field, message} <- @errors[error],
         true <- files[record["document"]] == original do
      {:ok, record["document"], [Skill.diagnostic(code, record["source"], field, message)]}
    else
      _ -> :error
    end
  end

  defp read_outcome(%{"invalid_field" => field} = record, files, original) do
    with true <- Enum.sort(Map.keys(record)) == Enum.sort(@common ++ ["invalid_field"]),
         true <- field in @fields,
         true <- files[record["document"]] == original,
         {:error, %{field: ^field}} <- Skill.parse(record["document"], original, %{}) do
      {:ok, nil, []}
    else
      _ -> :error
    end
  end

  defp read_outcome(record, files, original) do
    with true <- Enum.sort(Map.keys(record)) == Enum.sort(@common ++ @success),
         true <- portable_path?(record["portable"]),
         {:ok, projected} <- Map.fetch(files, record["portable"]),
         true <- record["portable_sha256"] == digest(projected),
         {:ok, source_data, body} <- Skill.frontmatter(original),
         true <-
           record["document"] == record["portable"] or files[record["document"]] == original,
         {:ok, %{metadata: data, body: ^body}} <- Skill.parse(record["portable"], projected, %{}),
         true <- faithful?(source_data, data, record["metadata_json_fields"]) do
      ignored = if record["document"] == record["portable"], do: nil, else: record["document"]
      {:ok, ignored, []}
    else
      _ -> :error
    end
  end

  defp faithful?(source, target, fields) when is_list(fields) do
    metadata = Map.get(source, "metadata", %{})
    target_metadata = Map.get(target, "metadata", %{})

    if is_map(metadata) and is_map(target_metadata) and
         Enum.all?(fields, &is_binary/1) and length(fields) == length(Enum.uniq(fields)) and
         Enum.sort(fields) ==
           Enum.sort(for {key, value} <- metadata, not is_binary(value), do: key) do
      encoded =
        Enum.reduce(fields, metadata, fn key, acc -> Map.put(acc, key, target_metadata[key]) end)

      json_matches =
        Enum.all?(fields, fn key ->
          case target_metadata[key] do
            value when is_binary(value) -> JSON.decode(value) == {:ok, metadata[key]}
            _ -> false
          end
        end)

      projected =
        if Map.has_key?(source, "metadata"),
          do: Map.put(source, "metadata", encoded),
          else: source

      with true <- json_matches,
           {:ok, projected} <- project_tools(projected) do
        projected == target
      else
        _ -> false
      end
    else
      false
    end
  end

  defp faithful?(_, _, _), do: false

  defp project_tools(data) do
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

  defp portable_path?(path) do
    Path.safe?(path) and match?(["skills", _, "SKILL.md"], String.split(path, "/"))
  end

  defp unique_records?(records) do
    Enum.all?(records, &is_map/1) and
      Enum.all?(["source", "document"], fn key ->
        values = Enum.map(records, & &1[key])
        Enum.all?(values, &is_binary/1) and length(values) == MapSet.size(MapSet.new(values))
      end) and
      then(
        for(
          record <- records,
          not Map.has_key?(record, "error") and not Map.has_key?(record, "invalid_field"),
          do: record["portable"]
        ),
        fn targets ->
          Enum.all?(targets, &is_binary/1) and length(targets) == MapSet.size(MapSet.new(targets))
        end
      )
  end

  defp invalid_index do
    Skill.diagnostic(
      :invalid_native_skill_projection,
      "plugin.json",
      "extensions." <> @extension,
      "native skill projection metadata does not match its preserved documents"
    )
  end
end
