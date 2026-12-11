defmodule Backplane.PluginProtocol.Skill do
  @moduledoc false
  alias Backplane.PluginProtocol.Manifest
  alias Backplane.SkillProtocol.{Diagnostic, Validator}

  @name ~r/\A[\p{Ll}\p{N}]+(?:-[\p{Ll}\p{N}]+)*\z/u

  def parse(path, bytes, files) do
    with {:ok, metadata, body} <- frontmatter(bytes),
         :ok <- validate_keys(metadata),
         :ok <- validate(metadata, path) do
      root = Path.dirname(path)

      resources =
        Map.filter(files, fn {p, _} -> p != path and String.starts_with?(p, root <> "/") end)

      {:ok,
       %{
         path: path,
         root: root,
         name: metadata["name"],
         description: metadata["description"],
         content: bytes,
         body: body,
         metadata: metadata,
         files: resources
       }}
    else
      {:error, %Diagnostic{code: reason, message: message, context: context}} ->
        {:error,
         diagnostic(:invalid_skill, path, context.field, message)
         |> Map.merge(%{reason: reason, context: context})}

      {:error, field, message} ->
        {:error, diagnostic(:invalid_skill, path, field, message)}
    end
  end

  @doc false
  def frontmatter(bytes) when is_binary(bytes) do
    with true <- String.valid?(bytes),
         [yaml, body] <-
           Regex.run(
             ~r/\A(?:\x{FEFF})?---[ \t]*\r?\n(.*?)\r?\n---[ \t]*(?:\r?\n|\z)(.*)\z/su,
             bytes,
             capture: :all_but_first
           ),
         true <- byte_size(yaml) <= 262_144,
         {:ok, metadata} when is_map(metadata) <- Formata.decode(yaml, :yaml) do
      {:ok, metadata, body}
    else
      _ -> {:error, "frontmatter", "skill frontmatter must be a bounded UTF-8 YAML mapping"}
    end
  end

  def frontmatter(_),
    do: {:error, "frontmatter", "skill frontmatter must be a bounded UTF-8 YAML mapping"}

  @doc false
  def valid_name?(name) when is_binary(name),
    do: String.length(name) in 1..64 and Regex.match?(@name, name)

  def valid_name?(_), do: false

  @doc false
  def portable_tools(value) when is_binary(value), do: {:ok, value}

  def portable_tools([_ | _] = tools) do
    if Enum.all?(tools, fn tool ->
         is_binary(tool) and tool != "" and String.valid?(tool) and
           not String.contains?(tool, "\0") and not Regex.match?(~r/\s/u, tool)
       end),
       do: {:ok, Enum.join(tools, " ")},
       else: :error
  end

  def portable_tools(_), do: :error

  @doc false
  def native_projection(manifest, files),
    do: Backplane.PluginProtocol.Skill.Projection.read(manifest, files)

  @doc false
  def diagnostic(code, path, field, message) do
    Manifest.diag(:error, code, path, message)
    |> Map.put(:component, "skill")
    |> Map.put(:field, field)
  end

  defp string_keys?(map) when is_map(map),
    do: Enum.all?(map, fn {key, value} -> is_binary(key) and string_keys?(value) end)

  defp string_keys?(_value), do: true

  defp validate_keys(metadata) do
    if string_keys?(metadata) do
      :ok
    else
      field =
        if is_map(metadata["metadata"]) and not string_keys?(metadata["metadata"]),
          do: "metadata",
          else: "frontmatter"

      {:error, field, "skill mapping keys must be strings"}
    end
  end

  defp validate(data, path) do
    name = data["name"]

    with :ok <-
           check(
             valid_name?(name),
             "name",
             "name must be lowercase kebab-case with at most 64 characters"
           ),
         :ok <- Validator.validate_path(name, path),
         :ok <-
           check(
             text?(data["description"], 1024),
             "description",
             "description must contain 1 to 1024 characters"
           ),
         :ok <- optional(data, "license", &is_binary/1),
         :ok <- optional(data, "compatibility", &text?(&1, 500)),
         :ok <- optional(data, "allowed-tools", &is_binary/1),
         :ok <- optional(data, "disable-model-invocation", &is_boolean/1),
         :ok <- optional(data, "user-invocable", &is_boolean/1),
         :ok <-
           optional(data, "metadata", fn value ->
             is_map(value) and Enum.all?(value, fn {k, v} -> is_binary(k) and is_binary(v) end)
           end) do
      :ok
    end
  end

  defp text?(value, max),
    do: is_binary(value) and String.length(value) in 1..max and String.trim(value) != ""

  defp optional(data, key, validator),
    do: check(not Map.has_key?(data, key) or validator.(data[key]), key, "invalid skill " <> key)

  defp check(true, _field, _message), do: :ok
  defp check(false, field, message), do: {:error, field, message}
end
