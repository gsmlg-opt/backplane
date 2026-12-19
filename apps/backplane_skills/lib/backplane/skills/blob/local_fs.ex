defmodule Backplane.Skills.Blob.LocalFS do
  @moduledoc """
  Local filesystem storage for content-addressed skill archive blobs.
  """

  alias Backplane.Settings

  @ref_regex ~r/\Asha256\/[0-9a-f]{64}\.tar\.gz\z/

  @type blob_ref :: String.t()

  @spec default_root() :: String.t()
  def default_root do
    :user_data
    |> :filename.basedir("backplane")
    |> Path.join("skills_blobs")
  end

  @spec put(binary(), keyword()) :: {:ok, blob_ref()} | {:error, term()}
  def put(bytes, opts \\ []) when is_binary(bytes) do
    hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    ref = "sha256/#{hash}.tar.gz"

    with {:ok, path} <- path_for_ref(ref, opts),
         :ok <- atomic_write(path, bytes, hash) do
      {:ok, ref}
    else
      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec put_file(String.t(), keyword()) :: {:ok, blob_ref()} | {:error, term()}
  def put_file(source_path, opts \\ [], reserve \\ fn _ -> :ok end) when is_binary(source_path) do
    with {:ok, root} <- root(opts),
         {:ok, tmp_path, hash} <- copy_to_temp(source_path, root) do
      ref = "sha256/#{hash}.tar.gz"

      try do
        with :ok <- reserve.(ref),
             :ok <- commit_temp(tmp_path, Path.join(root, ref), hash) do
          {:ok, ref}
        end
      after
        File.rm(tmp_path)
      end
    end
  end

  @spec get(blob_ref(), keyword()) :: {:ok, Enumerable.t()} | {:error, term()}
  def get(ref, opts \\ []) do
    # Open before returning. A reader holds the inode even if the last DB
    # reference goes away and a collector later renames/unlinks the path.
    with {:ok, path} <- path_for_ref(ref, opts),
         {:ok, file} <- File.open(path, [:binary, :read]) do
      stream = Stream.resource(fn -> file end, &read_next/1, &File.close/1)
      {:ok, stream}
    else
      {:error, {:invalid_root, _root}} = error -> error
      _ -> {:error, :not_found}
    end
  end

  defp read_next(file) do
    case IO.binread(file, 64 * 1024) do
      :eof -> {:halt, file}
      {:error, reason} -> raise File.Error, reason: reason, action: "read", path: "skill archive"
      bytes -> {[bytes], file}
    end
  end

  def read_chunk(ref, index, size) when index >= 0 and size > 0 do
    with {:ok, path} <- path_for_ref(ref, []),
         {:ok, result} <- File.open(path, [:read, :binary, :raw], &chunk(&1, index, size)) do
      result
    else
      _ -> {:error, :not_found}
    end
  end

  defp chunk(file, index, size) do
    with {:ok, bytes} <- :file.position(file, :eof) do
      count = max(1, div(bytes + size - 1, size))

      case :file.pread(file, index * size, size) do
        {:ok, chunk} -> {:ok, chunk, count}
        :eof when bytes == 0 and index == 0 -> {:ok, <<>>, count}
        :eof -> {:error, :chunk_not_found}
        {:error, _} = error -> error
      end
    end
  end

  def verify(ref, opts) do
    case path_for_ref(ref, opts) do
      {:ok, path} -> verify_file(path, ref)
      :error -> {:error, :invalid_ref}
      {:error, _} = error -> error
    end
  end

  @doc false
  def verify_file(path, ref) do
    with {:ok, %{type: :regular}} <- File.lstat(path),
         {:ok, hash} <- sha256_file(path),
         true <- ref == "sha256/#{hash}.tar.gz" do
      :ok
    else
      {:ok, _} -> {:error, :not_regular}
      false -> {:error, :integrity_mismatch}
      {:error, :enoent} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  @spec exists?(blob_ref(), keyword()) :: boolean()
  def exists?(ref, opts \\ []) do
    case path_for_ref(ref, opts) do
      {:ok, path} -> File.regular?(path)
      _ -> false
    end
  end

  @spec delete(blob_ref(), keyword()) :: :ok | {:error, term()}
  def delete(ref, opts \\ []) do
    case path_for_ref(ref, opts) do
      {:ok, path} ->
        case File.rm(path) do
          :ok -> :ok
          {:error, :enoent} -> :ok
          {:error, reason} -> {:error, reason}
        end

      {:error, {:invalid_root, _root}} = error ->
        error

      :error ->
        :ok
    end
  end

  defp path_for_ref(ref, opts) do
    with true <- valid_ref?(ref),
         {:ok, root} <- root(opts) do
      "sha256/" <> filename = ref
      {:ok, Path.join([root, "sha256", filename])}
    else
      false -> :error
      {:error, _} = error -> error
    end
  end

  defp atomic_write(path, bytes, hash) do
    tmp_path = Path.join(Path.dirname(path), ".#{hash}.#{Ecto.UUID.generate()}.tmp")

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(tmp_path, bytes, [:binary, :exclusive]),
         :ok <- commit_temp(tmp_path, path, hash) do
      :ok
    else
      {:error, reason} ->
        File.rm(tmp_path)
        {:error, reason}
    end
  end

  defp copy_to_temp(source_path, root) do
    tmp_path =
      Path.join([
        root,
        "sha256",
        ".upload.#{Ecto.UUID.generate()}.tmp"
      ])

    with :ok <- File.mkdir_p(Path.dirname(tmp_path)),
         {:ok, hash} <- copy_file_with_hash(source_path, tmp_path) do
      {:ok, tmp_path, hash}
    else
      {:error, reason} ->
        File.rm(tmp_path)
        {:error, reason}
    end
  end

  defp copy_file_with_hash(source_path, tmp_path) do
    case File.open(source_path, [:read, :binary]) do
      {:ok, source} ->
        try do
          case File.open(tmp_path, [:write, :binary, :exclusive]) do
            {:ok, target} ->
              try do
                copy_chunks(source, target, :crypto.hash_init(:sha256))
              after
                File.close(target)
              end

            {:error, reason} ->
              {:error, reason}
          end
        after
          File.close(source)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp copy_chunks(source, target, hash_state) do
    case IO.binread(source, 64 * 1024) do
      :eof ->
        hash = hash_state |> :crypto.hash_final() |> Base.encode16(case: :lower)
        {:ok, hash}

      {:error, reason} ->
        {:error, reason}

      chunk ->
        with :ok <- IO.binwrite(target, chunk),
             do: copy_chunks(source, target, :crypto.hash_update(hash_state, chunk))
    end
  end

  defp commit_temp(tmp_path, path, hash) do
    # A same-filesystem rename replaces a corrupt destination without a gap.
    case verify_file(path, "sha256/#{hash}.tar.gz") do
      :ok ->
        File.rm(tmp_path)

      {:error, reason} when reason in [:integrity_mismatch, :not_found] ->
        File.rename(tmp_path, path)

      {:error, _} = error ->
        error
    end
  end

  defp sha256_file(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        try do
          hash =
            io
            |> IO.binstream(64 * 1024)
            |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
            |> :crypto.hash_final()
            |> Base.encode16(case: :lower)

          {:ok, hash}
        after
          File.close(io)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  def valid_ref?(ref) when is_binary(ref), do: Regex.match?(@ref_regex, ref)
  def valid_ref?(_), do: false

  def root(opts) do
    case Keyword.fetch(opts, :root) do
      {:ok, root} -> normalize_root(root)
      :error -> Settings.get("skills.blob.local_root") |> normalize_root()
    end
  end

  defp normalize_root(root) when is_binary(root) do
    if String.trim(root) == "" do
      {:ok, default_root()}
    else
      require_absolute_root(root)
    end
  end

  defp normalize_root(nil), do: {:ok, default_root()}
  defp normalize_root(root), do: {:error, {:invalid_root, root}}

  defp require_absolute_root(root) do
    case Path.type(root) do
      :absolute -> {:ok, Path.expand(root)}
      _ -> {:error, {:invalid_root, root}}
    end
  end
end
