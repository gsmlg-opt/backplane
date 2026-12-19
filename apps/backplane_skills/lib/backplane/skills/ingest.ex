defmodule Backplane.Skills.Ingest do
  @moduledoc """
  Archive ingest pipeline for skills.
  """

  alias Backplane.Repo
  alias Backplane.Skills.Archive
  alias Backplane.Skills.Blob
  alias Backplane.Skills.Publication
  alias Backplane.Skills.Registry
  alias Backplane.Skills.Skill
  alias Backplane.Skills.WriteLock

  @doc "Ingest a skill archive from a path or Plug.Upload-like map."
  @spec ingest(String.t() | %{path: String.t()}, keyword() | map()) ::
          {:ok, Skill.t()} | {:error, term()}
  def ingest(path_or_upload, opts \\ []) do
    opts = normalize_opts(opts)
    blob_opts = Keyword.get(opts, :blob, [])
    archive_opts = Keyword.get(opts, :archive, [])

    with {:ok, path, filename} <- archive_path(path_or_upload),
         {:ok, inspected} <- Archive.inspect(path_or_upload, archive_opts),
         content_hash <- String.replace_prefix(inspected.artifact_digest, "sha256:", ""),
         slug = resolve_slug(inspected, filename),
         attrs = build_attrs(inspected, slug, content_hash, "sha256/#{content_hash}.tar.gz"),
         publication = Publication.inspect_archive(path, attrs.id),
         {:ok, skill} <- transact_upsert(attrs, publication, path, blob_opts) do
      Registry.refresh()
      {:ok, skill}
    end
  end

  defp normalize_opts(opts) when is_map(opts), do: Map.to_list(opts)
  defp normalize_opts(opts) when is_list(opts), do: opts

  defp archive_path(path) when is_binary(path), do: {:ok, path, Path.basename(path)}

  defp archive_path(%{path: path} = upload) when is_binary(path) do
    {:ok, path, Map.get(upload, :filename) || Map.get(upload, "filename") || Path.basename(path)}
  end

  defp archive_path(_), do: {:error, :invalid_archive_path}

  defp build_attrs(inspected, slug, content_hash, archive_ref) do
    entry = inspected.skill_entry
    meta = inspected.meta

    %{
      id: "skill/#{slug}",
      slug: slug,
      name: entry.name,
      description: entry.description || "",
      tags: entry.tags || [],
      content: entry.content,
      content_hash: content_hash,
      version: entry.version || string_meta(meta, "version"),
      license: entry.license || string_meta(meta, "license"),
      homepage: entry.homepage || string_meta(meta, "homepage"),
      author: entry.author || string_meta(meta, "author"),
      meta: meta,
      archive_ref: archive_ref,
      size_bytes: inspected.size_bytes,
      file_count: inspected.file_count,
      source_kind: "archive"
    }
  end

  defp resolve_slug(%{meta: meta, skill_entry: entry}, filename) do
    [
      string_meta(meta, "slug"),
      entry.name,
      archive_filename_root(filename)
    ]
    |> Enum.map(&slugify/1)
    |> Enum.find("skill", &(&1 != ""))
  end

  defp string_meta(meta, key) do
    case Map.get(meta, key) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp archive_filename_root(filename) do
    filename = Path.basename(to_string(filename))

    case Regex.run(~r/\A(.+)\.tar\.gz\z/i, filename) do
      [_match, root] -> root
      nil -> Path.rootname(filename)
    end
  end

  defp slugify(value) when is_binary(value) do
    value
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  defp slugify(_), do: ""

  defp transact_upsert(attrs, publication, path, blob_opts) do
    Repo.transact(fn ->
      WriteLock.skills([attrs])

      with {:ok, current} <- archive_owner(attrs),
           {:ok, ref} <- Blob.attach(path, "sha256:" <> attrs.content_hash, blob_opts) do
        if current.content_hash == attrs.content_hash and current.archive_ref == ref do
          {:ok, current}
        else
          with {:ok, skill} <- Repo.insert_or_update(Skill.changeset(current, attrs)) do
            case publication do
              {:ok, bundle} -> Publication.commit(skill, bundle, ref, blob_opts)
              {:error, reason} -> Publication.mark_invalid(skill, reason)
            end
          end
        end
      end
    end)
  end

  defp archive_owner(%{id: id, slug: slug}) do
    import Ecto.Query

    case Repo.all(from s in Skill, where: s.id == ^id or s.slug == ^slug, lock: "FOR UPDATE") do
      [] -> {:ok, %Skill{}}
      [%Skill{id: ^id, slug: ^slug, source_kind: "archive"} = skill] -> {:ok, skill}
      _ -> {:error, {:slug_conflict, slug}}
    end
  end
end
