defmodule Backplane.SkillProtocol.Validator do
  @moduledoc """
  Separate document validation profiles and package-relative name validation.

  `validate/2` checks document metadata. `validate_path/2` independently checks
  whether the declared name matches the document's immediate parent directory.
  Hosts opt into the path check; legacy discovery keeps its existing behavior.
  """

  alias Backplane.SkillProtocol.{Diagnostic, Document, Error}

  @name ~r/^[a-z0-9]+(?:-[a-z0-9]+)*$/

  @spec validate(Document.t(), keyword()) :: {:ok, Document.t()} | {:error, Error.t()}
  def validate(%Document{} = document, opts \\ []) do
    profile = Keyword.get(opts, :profile, :standard)
    diagnostics = diagnostics(document, profile, opts)
    errors = Enum.filter(diagnostics, &(&1.severity == :error))

    if errors == [] do
      {:ok, %{document | diagnostics: diagnostics}}
    else
      {:error,
       Error.new(:invalid_document, :validate, "document failed #{profile} validation",
         context: %{diagnostics: diagnostics}
       )}
    end
  end

  @doc """
  Checks a document or declared name against its package-relative document path.

  The path must contain a parent directory and use safe, nonempty `/`-separated
  segments. Absolute paths, traversal, drive prefixes, backslashes, invalid UTF-8,
  and NUL return an `:invalid_path` diagnostic. Percent sequences and other valid
  filename bytes are compared literally, without URL decoding. This check does
  not access the filesystem or validate metadata, the name's format, or the
  document's filename; use `validate/2` separately.

  A mismatch returns a `:name_directory_mismatch` diagnostic with `:field`,
  `:path`, `:declared_name`, and `:expected_name` in its context. The document
  and source bytes are never rewritten.

      iex> Backplane.SkillProtocol.Validator.validate_path("example", "skills/example/SKILL.md")
      :ok
  """
  @spec validate_path(Document.t() | String.t(), String.t()) ::
          :ok | {:error, Diagnostic.t()}
  def validate_path(%Document{name: name}, path), do: validate_path(name, path)

  def validate_path(name, path) do
    with {:ok, expected} <- parent_name(path) do
      if name == expected do
        :ok
      else
        {:error,
         diag(
           :name_directory_mismatch,
           "declared name #{inspect(name)} does not match parent directory #{inspect(expected)}",
           :error,
           %{field: "name", path: path, declared_name: name, expected_name: expected}
         )}
      end
    end
  end

  defp parent_name(path) when is_binary(path) do
    with true <- String.valid?(path),
         :relative <- Path.type(path),
         false <- String.contains?(path, ["\\", <<0>>]),
         segments when length(segments) > 1 <- String.split(path, "/", trim: false),
         true <- Enum.all?(segments, &safe_path_segment?/1) do
      {:ok, Enum.at(segments, -2)}
    else
      _ -> invalid_path(path)
    end
  end

  defp parent_name(path), do: invalid_path(path)

  defp safe_path_segment?(segment) do
    segment not in ["", ".", ".."] and not Regex.match?(~r/^[A-Za-z]:/, segment)
  end

  defp invalid_path(path) do
    {:error,
     diag(
       :invalid_path,
       "skill path must be a safe package-relative path with a parent directory",
       :error,
       %{field: "path", path: path}
     )}
  end

  defp diagnostics(document, profile, opts) do
    []
    |> require_name(document, profile)
    |> require_description(document, profile)
    |> validate_invocation(document)
    |> validate_capabilities(document, opts)
    |> Enum.reverse()
  end

  defp require_name(acc, %Document{name: name}, :legacy) when is_binary(name) and name != "",
    do: acc

  defp require_name(acc, %Document{name: name}, _profile) when is_binary(name) and name != "" do
    if Regex.match?(@name, name),
      do: acc,
      else: [diag(:invalid_name, "name must be lowercase kebab-case") | acc]
  end

  defp require_name(acc, _document, _profile), do: [diag(:missing_name, "name is required") | acc]

  defp require_description(acc, %Document{description: value}, _profile)
       when is_binary(value) and value != "",
       do: acc

  defp require_description(acc, _document, :legacy),
    do: [diag(:missing_description, "description is missing", :warning) | acc]

  defp require_description(acc, _document, _profile),
    do: [diag(:missing_description, "description is required") | acc]

  defp validate_invocation(acc, %Document{metadata: metadata}) do
    Enum.reduce(["disable-model-invocation", "user-invocable"], acc, fn key, current ->
      case Map.fetch(metadata, key) do
        :error ->
          current

        {:ok, value} when is_boolean(value) ->
          current

        {:ok, _} ->
          [
            diag(:invalid_invocation_flag, "#{key} must be boolean", :error, %{field: key})
            | current
          ]
      end
    end)
  end

  defp validate_capabilities(acc, %Document{metadata: metadata}, opts) do
    supported = MapSet.new(Keyword.get(opts, :supported_capabilities, []))
    case Map.fetch(metadata, "backplane") do
      :error -> acc
      {:ok, nil} -> acc
      {:ok, []} -> acc
      {:ok, extension} when is_map(extension) -> validate_required_capabilities(acc, extension, supported)
      {:ok, _extension} -> [diag(:invalid_backplane_extension, "backplane metadata must be an object") | acc]
    end
  end

  defp validate_required_capabilities(acc, extension, supported) do
    case Map.fetch(extension, "required-capabilities") do
      :error -> acc
      {:ok, nil} -> acc
      {:ok, required} when is_list(required) ->
        invalid = Enum.reject(required, &is_binary/1)
        missing = Enum.reject(required, &(MapSet.member?(supported, &1)))

        acc
        |> then(fn current ->
          if invalid == [],
            do: current,
            else: [
              diag(:invalid_required_capabilities, "required capabilities must be a list of strings", :error, %{invalid: invalid})
              | current
            ]
        end)
        |> then(fn current ->
          if invalid == [] and missing != [],
            do: [diag(:unsupported_capability, "a required capability is unsupported", :error, %{capabilities: missing}) | current],
            else: current
        end)

      {:ok, _required} -> [diag(:invalid_required_capabilities, "required capabilities must be a list of strings") | acc]
    end
  end

  defp diag(code, message, severity \\ :error, context \\ %{}),
    do: Diagnostic.new(code, :validate, severity, message, context)
end
