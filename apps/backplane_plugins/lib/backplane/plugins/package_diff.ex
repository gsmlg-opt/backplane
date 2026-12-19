defmodule Backplane.Plugins.PackageDiff do
  @moduledoc "Bounded, read-only review of package content and file permissions."
  alias Backplane.PluginProtocol.{Archive, Skill}

  @max_files 100
  @max_text 4_096
  @max_lines 100
  @sensitive ~r/(?:token|secret|api[_-]?key|authorization|bearer|password|credential|private[ _-]key|https?:\/\/[^\s\/]+@)/i

  def compare(before, candidate) do
    paths =
      Map.keys(before.files)
      |> Kernel.++(Map.keys(candidate.files))
      |> Enum.uniq()
      |> Enum.filter(fn path ->
        before.files[path] != candidate.files[path] or before.modes[path] != candidate.modes[path]
      end)
      |> Enum.sort()

    changes =
      for path <- Enum.take(paths, @max_files) do
        old = before.files[path]
        new = candidate.files[path]
        kind = category(path, before.modes[path], candidate.modes[path])

        %{
          path: path,
          kind: kind,
          action: action(old, new),
          old_mode: mode(before.modes[path]),
          new_mode: mode(candidate.modes[path]),
          old_digest: digest(old),
          new_digest: digest(new),
          text: text(kind, old || "", new || ""),
          invocation: if(kind == :skill, do: {policy(old), policy(new)})
        }
      end

    %{changes: changes, total: length(paths), omitted: max(0, length(paths) - @max_files)}
  end

  defp category("plugin.json", _, _), do: :manifest

  defp category(path, old, new) do
    cond do
      String.ends_with?(path, "mcp.json") ->
        :mcp

      Path.basename(path) == "SKILL.md" ->
        :skill

      executable?(old) or executable?(new) or String.contains?(path, "/scripts/") ->
        :script

      Path.extname(path) in ~w(.env .json .toml .yml .yaml .ini .conf .pem .key) or
          String.starts_with?(Path.basename(path), ".env") ->
        :configuration

      true ->
        :resource
    end
  end

  defp executable?(value), do: is_integer(value) and Bitwise.band(value, 0o111) != 0
  defp action(nil, _), do: :added
  defp action(_, nil), do: :removed
  defp action(_, _), do: :changed
  defp mode(nil), do: nil
  defp mode(n), do: String.pad_leading(Integer.to_string(n, 8), 4, "0")
  defp digest(nil), do: nil
  defp digest(value), do: Archive.digest(value)

  defp policy(nil), do: nil

  defp policy(bytes) do
    case Skill.frontmatter(bytes) do
      {:ok, data, _} ->
        case Map.get(data, "disable-model-invocation", false) do
          true -> :manual
          false -> :automatic
          _ -> :unknown
        end

      _ ->
        :unknown
    end
  end

  # Do not parse, print or interpolate configuration values.
  defp text(kind, _, _) when kind in [:mcp, :configuration], do: :redacted
  defp text(_, value, value), do: nil

  defp text(_, old, new) do
    with {:ok, left} <- lines(old), {:ok, right} <- lines(new) do
      for {operation, lines} <- List.myers_difference(left, right),
          operation != :eq,
          line <- lines,
          into: "",
          do: if(operation == :del, do: "- ", else: "+ ") <> line <> "\n"
    end
  end

  defp lines(bytes) when byte_size(bytes) > @max_text, do: :digest_only

  defp lines(bytes) do
    cond do
      not String.valid?(bytes) or String.contains?(bytes, "\0") ->
        :digest_only

      Regex.match?(@sensitive, bytes) ->
        :redacted

      true ->
        lines = String.split(bytes, "\n", parts: @max_lines + 1)
        if length(lines) > @max_lines, do: :digest_only, else: {:ok, lines}
    end
  end
end
