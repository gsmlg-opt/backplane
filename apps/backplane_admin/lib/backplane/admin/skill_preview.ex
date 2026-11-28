defmodule Backplane.Admin.SkillPreview do
  @moduledoc false

  alias Backplane.SkillProtocol.Parser
  alias Backplane.Skills

  @max_file_preview_bytes 512 * 1024
  @highlight [engine: :syntect, opts: [theme: "Catppuccin Macchiato"]]

  def markdown(source) do
    render(source,
      plugins: [MDExGFM],
      render: [unsafe: false, hardbreaks: true],
      sanitize: [rm_tags: ["img"]]
    )
  end

  def code(source, language) do
    render(%MDEx.Document{nodes: [%MDEx.CodeBlock{info: language, literal: source}]}, [])
  end

  def yaml_lines(source) do
    [{"pre", attrs, [{"code", _, nodes}]}] =
      source |> code("yaml") |> LazyHTML.from_fragment() |> LazyHTML.to_tree()

    lines =
      nodes
      |> split_lines()
      |> Enum.take(length(String.split(source, "\n")))
      |> Enum.map(&Floki.raw_html/1)

    {attrs |> Map.new() |> Map.get("style"), lines}
  end

  defp render(input, options) do
    case MDEx.to_html(input, Keyword.put(options, :syntax_highlight, @highlight)) do
      {:ok, html} -> html
      {:error, %MDExNative.SyntaxHighlightError{}} -> MDEx.to_html!(input, options)
    end
  end

  defp split_lines(nodes) do
    nodes
    |> Enum.reduce([[]], fn node, [current | previous] ->
      [first | rest] = split_token(node)
      Enum.reduce(rest, [Enum.reverse(first, current) | previous], &[Enum.reverse(&1) | &2])
    end)
    |> Enum.reverse()
    |> Enum.map(&Enum.reverse/1)
  end

  defp split_token(text) when is_binary(text) do
    Enum.map(String.split(text, "\n"), fn
      "" -> []
      text -> [text]
    end)
  end

  defp split_token({tag, attrs, children}) do
    Enum.map(split_lines(children), fn
      [] -> []
      line -> [{tag, attrs, line}]
    end)
  end

  def load(%{archive_ref: path} = skill) when is_binary(path) and path != "" do
    case Skills.inspect_bundle(skill) do
      {:ok, bundle} ->
        %{
          entrypoint: bundle.manifest.entrypoint,
          files: bundle.manifest.files,
          contents:
            Map.filter(bundle.files, fn {path, bytes} ->
              path != bundle.manifest.entrypoint and byte_size(bytes) <= @max_file_preview_bytes
            end),
          frontmatter: {:original, bundle.document.frontmatter_raw},
          body: bundle.document.body_raw,
          archive_error: false
        }

      {:error, _reason} ->
        %{stored_document(skill) | archive_error: true}
    end
  end

  def load(skill), do: stored_document(skill)

  def file(preview, path) do
    case Map.fetch(preview.contents, path) do
      {:ok, bytes} -> file_content(path, bytes)
      :error -> :too_large
    end
  end

  defp file_content(path, bytes) do
    case image_type(bytes) do
      nil ->
        cond do
          not String.valid?(bytes) or String.contains?(bytes, <<0>>) -> :binary
          String.downcase(Path.extname(path)) in [".md", ".markdown"] -> {:markdown, bytes}
          true -> {:text, bytes, code_language(path)}
        end

      mime ->
        {:image, "data:#{mime};base64,#{Base.encode64(bytes)}"}
    end
  end

  defp code_language(path) do
    case path |> Path.extname() |> String.trim_leading(".") |> String.downcase() do
      "yml" ->
        "yaml"

      language ->
        if Regex.match?(~r/\A[a-z0-9][a-z0-9+_-]{0,15}\z/, language), do: language, else: "text"
    end
  end

  defp image_type(<<137, 80, 78, 71, 13, 10, 26, 10, _::binary>>), do: "image/png"
  defp image_type(<<255, 216, 255, _::binary>>), do: "image/jpeg"
  defp image_type(<<"GIF87a", _::binary>>), do: "image/gif"
  defp image_type(<<"GIF89a", _::binary>>), do: "image/gif"
  defp image_type(<<"RIFF", _::32, "WEBP", _::binary>>), do: "image/webp"
  defp image_type(_), do: nil

  defp stored_document(skill) do
    content = skill.content || ""

    {frontmatter, body} =
      case Parser.parse(content) do
        {:ok, document} -> {{:original, document.frontmatter_raw}, document.body_raw}
        {:error, _reason} -> {{:stored, metadata_yaml(skill)}, content}
      end

    %{
      entrypoint: "SKILL.md",
      files: [],
      contents: %{},
      frontmatter: frontmatter,
      body: body,
      archive_error: false
    }
  end

  defp metadata_yaml(skill) do
    metadata =
      skill
      |> Map.take([:name, :description, :tags, :category, :version, :license, :author, :homepage])
      |> Map.reject(fn {_key, value} -> value in [nil, "", []] end)
      |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)

    case Formata.encode(metadata, :yaml) do
      {:ok, yaml} -> yaml
      {:error, _reason} -> nil
    end
  end
end
