defmodule Backplane.LLM.Images.Store do
  @moduledoc """
  Durable, single-volume image storage. A captured original can be finished after
  a worker restart. Only a fully published result is readable. The caller owns
  asset authorization, expiration, and leases on in-use inputs.
  """

  import Bitwise, only: [band: 2]

  alias Backplane.Settings
  alias Formata.JSON

  @mib 1_048_576
  @hard_original_bytes 128 * @mib
  @hard_preview_bytes 8 * @mib
  @manifest_bytes 64 * 1_024
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  def default_root, do: Path.join(:filename.basedir(:user_data, "backplane"), "images")

  @doc "Maximum generated original bytes, after applying the codec's hard bound."
  def output_limit, do: original_limit("generated")

  @doc "Maximum accepted upload size before reading an HTTP request body."
  def upload_limit, do: original_limit("uploaded")

  @doc "Exercises the configured volume and installed codecs before a billable submission."
  def preflight do
    with {:ok, pixels, preview_bytes} <- processing_limits(),
         bytes when bytes > 0 <- output_limit(),
         {:ok, objects} <- objects_root(),
         :ok <- ensure_objects(objects),
         :ok <- with_temp(objects, fn tmp -> store_file(Path.join(tmp, "probe"), <<0>>) end) do
      check_codecs(pixels, preview_bytes)
    else
      0 -> {:error, :image_service_unconfigured}
      error -> error
    end
  end

  defp check_codecs(pixels, preview_bytes) do
    case run_codec(["--self-test", Integer.to_string(pixels), Integer.to_string(preview_bytes)]) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :image_service_unconfigured}
    end
  end

  @doc "Publishes once under a server-issued UUID. An existing asset is immutable."
  def publish(id, bytes, mime, %{"source" => source} = metadata)
      when is_binary(bytes) and source in ["uploaded", "generated"] do
    with {:ok, dir} <- directory(id),
         :ok <- within_budget(bytes, original_limit(source)),
         :ok <- check_signature(bytes, mime) do
      with_capacity(source, fn ->
        capture = %{"sha256" => digest(bytes), "mime_type" => mime, "metadata" => metadata}

        with :ok <- ensure_parent(dir),
             :ok <- private_directory(dir),
             :ok <- write_capture(dir, bytes, capture) do
          finish(dir, id, capture)
        end
      end)
    end
  end

  def publish(_id, _bytes, _mime, _metadata), do: {:error, :invalid_arguments}

  @doc "Recovers from local files only, including a captured original awaiting its preview."
  def recover(id) do
    with {:ok, dir} <- directory(id),
         {:ok, capture} <- load_json(Path.join([dir, "input", "capture.json"])),
         {:ok, descriptor} <- finish(dir, id, capture),
         {:ok, _} <-
           verified_read(Path.join([dir, "input", "original"]), descriptor, @hard_original_bytes),
         {:ok, _} <- read_preview(dir, descriptor) do
      {:ok, descriptor}
    end
  end

  def read(id, variant) when variant in [:original, :preview] do
    with {:ok, dir} <- directory(id),
         {:ok, descriptor} <- manifest(dir, id) do
      case variant do
        :original ->
          verified_read(Path.join([dir, "input", "original"]), descriptor, @hard_original_bytes)

        :preview ->
          read_preview(dir, descriptor)
      end
    end
  end

  def read(_id, _variant), do: {:error, :invalid_arguments}

  def delete(id) do
    with {:ok, dir} <- directory(id) do
      case File.rm_rf(dir) do
        {:ok, _} -> :ok
        {:error, _, _} -> {:error, :storage_failure}
      end
    end
  end

  defp write_capture(dir, bytes, capture) do
    with_temp(dir, fn tmp ->
      destination = Path.join(dir, "input")

      with :ok <- store_file(Path.join(tmp, "original"), bytes),
           :ok <- store_json(Path.join(tmp, "capture.json"), capture),
           :ok <- commit_directory(tmp, destination),
           {:ok, stored} <- load_json(Path.join(destination, "capture.json")) do
        if stored == capture, do: :ok, else: {:error, :storage_failure}
      end
    end)
  end

  defp finish(dir, id, capture) do
    case manifest(dir, id) do
      {:ok, descriptor} -> {:ok, descriptor}
      {:error, :asset_not_found} -> render(dir, id, capture)
      error -> error
    end
  end

  defp render(dir, id, capture) do
    with_temp(dir, fn work ->
      source = Path.join([dir, "input", "original"])
      preview = Path.join(work, "preview")

      with {:ok, pixels, limit} <- processing_limits(),
           {:ok, original} <- read_file(source, @hard_original_bytes),
           true <- digest(original) == capture["sha256"],
           :ok <- check_signature(original, capture["mime_type"]),
           {:ok, info} <- decode(source, preview, pixels, limit),
           :ok <- check_signature(original, info["mime_type"]),
           {:ok, preview_bytes} <- read_file(preview, div(limit, 4) * 3),
           descriptor <- descriptor(id, info, original, preview_bytes, capture),
           :ok <- store_json(Path.join(work, "manifest.json"), descriptor),
           :ok <- commit_directory(work, Path.join(dir, "result")) do
        manifest(dir, id)
      else
        false -> {:error, :storage_failure}
        error -> error
      end
    end)
  end

  defp descriptor(id, info, original, preview, capture) do
    preview_info =
      Map.merge(info["preview"], %{"byte_size" => byte_size(preview), "sha256" => digest(preview)})

    Map.merge(info, %{
      "asset_id" => id,
      "byte_size" => byte_size(original),
      "sha256" => capture["sha256"],
      "metadata" => capture["metadata"],
      "preview" => preview_info
    })
  end

  defp processing_limits do
    pixels = positive_limit("image.max_pixels", 32_000_000, 64_000_000)
    preview_bytes = positive_limit("image.preview_max_bytes", 2 * @mib, @hard_preview_bytes)

    if pixels > 0 and preview_bytes > 0,
      do: {:ok, pixels, preview_bytes},
      else: {:error, :image_service_unconfigured}
  end

  defp decode(source, output, pixels, preview_bytes) do
    args = [source, output, Integer.to_string(pixels), Integer.to_string(preview_bytes)]
    with {:ok, json} <- run_codec(args), do: parse_info(json)
  end

  defp run_codec(args) do
    python = System.get_env("BACKPLANE_IMAGE_PYTHON") || System.find_executable("python3")
    helper = Application.app_dir(:backplane_llama, "priv/images/preview.py")

    if is_binary(python) and File.regular?(helper) do
      case System.cmd(python, ["-I", "-B", helper | args], stderr_to_stdout: true) do
        {output, 0} -> {:ok, output}
        {_, 2} -> {:error, :invalid_image}
        {_, 3} -> {:error, :payload_too_large}
        {_, 5} -> {:error, :image_service_unconfigured}
        _ -> {:error, :storage_failure}
      end
    else
      {:error, :image_service_unconfigured}
    end
  rescue
    _error in ErlangError -> {:error, :image_service_unconfigured}
  end

  defp parse_info(json) do
    case JSON.decode(json) do
      {:ok, %{"mime_type" => _, "width" => _, "height" => _, "preview" => %{}} = info} ->
        {:ok, info}

      _ ->
        {:error, :storage_failure}
    end
  end

  defp directory(id) when is_binary(id) do
    if Regex.match?(@uuid, id) do
      with {:ok, objects} <- objects_root() do
        key = digest(id)
        {:ok, Path.join([objects, binary_part(key, 0, 2), key])}
      end
    else
      {:error, :invalid_arguments}
    end
  end

  defp directory(_), do: {:error, :invalid_arguments}

  defp objects_root do
    case Settings.get("image.storage_dir") || default_root() do
      "/" <> _ = root -> {:ok, Path.join(root, "objects-v1")}
      _ -> {:error, :image_service_unconfigured}
    end
  end

  defp ensure_objects(objects) do
    with :ok <- storage_result(File.mkdir_p(Path.dirname(objects))),
         do: private_directory(objects)
  end

  defp ensure_parent(dir) do
    shard = Path.dirname(dir)
    objects = Path.dirname(shard)

    with :ok <- ensure_objects(objects), do: private_directory(shard)
  end

  defp private_directory(path) do
    case File.mkdir(path) do
      :ok ->
        with :ok <- storage_result(File.chmod(path, 0o700)),
             do: sync_directory(Path.dirname(path))

      {:error, :eexist} ->
        case File.lstat(path) do
          {:ok, %{type: :directory, mode: mode}} when band(mode, 0o077) == 0 -> :ok
          # Another worker may have created this store-owned directory and
          # not yet applied its mode. Close that window before writing inside.
          {:ok, %{type: :directory}} -> storage_result(File.chmod(path, 0o700))
          _ -> {:error, :storage_failure}
        end

      _ ->
        {:error, :storage_failure}
    end
  end

  defp with_temp(dir, fun) do
    tmp = Path.join(dir, ".staging-" <> Ecto.UUID.generate())

    with :ok <- private_directory(tmp) do
      try do
        fun.(tmp)
      after
        File.rm_rf(tmp)
      end
    end
  end

  defp commit_directory(tmp, destination) do
    with :ok <- sync_directory(tmp) do
      case File.rename(tmp, destination) do
        :ok -> sync_directory(Path.dirname(destination))
        {:error, reason} when reason in [:eexist, :enotempty] -> :ok
        _ -> {:error, :storage_failure}
      end
    end
  end

  defp sync_directory(path) do
    with {:ok, fd} <- :file.open(path, [:read, :raw, :directory]) do
      try do
        storage_result(:file.sync(fd))
      after
        :file.close(fd)
      end
    else
      _ -> {:error, :storage_failure}
    end
  end

  defp store_file(path, bytes), do: storage_result(File.write(path, bytes, [:exclusive, :sync]))

  defp store_json(path, value) do
    case Formata.encode(value, :json) do
      {:ok, json} when byte_size(json) <= @manifest_bytes -> store_file(path, json)
      _ -> {:error, :storage_failure}
    end
  end

  defp storage_result(:ok), do: :ok
  defp storage_result(_), do: {:error, :storage_failure}

  defp manifest(dir, id) do
    with {:ok, descriptor} <- load_json(Path.join([dir, "result", "manifest.json"])) do
      case descriptor do
        %{"asset_id" => ^id, "sha256" => _, "preview" => %{}} -> {:ok, descriptor}
        _ -> {:error, :storage_failure}
      end
    end
  end

  defp load_json(path) do
    with {:ok, bytes} <- read_file(path, @manifest_bytes) do
      case JSON.decode(bytes) do
        {:ok, %{} = map} -> {:ok, map}
        _ -> {:error, :storage_failure}
      end
    end
  end

  defp read_preview(dir, descriptor) do
    verified_read(
      Path.join([dir, "result", "preview"]),
      descriptor["preview"],
      @hard_preview_bytes
    )
  end

  defp verified_read(path, %{"byte_size" => size, "sha256" => hash}, max_bytes) do
    with {:ok, bytes} <- read_file(path, max_bytes) do
      if byte_size(bytes) == size and digest(bytes) == hash,
        do: {:ok, bytes},
        else: {:error, :storage_failure}
    end
  end

  defp verified_read(_path, _, _), do: {:error, :storage_failure}

  defp read_file(path, max_bytes) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: n}} when n > 0 and n <= max_bytes ->
        case File.read(path) do
          {:ok, bytes} when byte_size(bytes) == n -> {:ok, bytes}
          _ -> {:error, :storage_failure}
        end

      {:error, :enoent} ->
        {:error, :asset_not_found}

      _ ->
        {:error, :storage_failure}
    end
  end

  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  defp within_budget(_, 0), do: {:error, :image_service_unconfigured}
  defp within_budget(bytes, limit) when byte_size(bytes) <= limit, do: :ok
  defp within_budget(_, _), do: {:error, :payload_too_large}

  defp original_limit("uploaded"),
    do: positive_limit("image.upload_max_bytes", 10 * @mib, @hard_original_bytes)

  defp original_limit("generated"),
    do: positive_limit("image.output_max_bytes", 32 * @mib, @hard_original_bytes)

  defp positive_limit(key, default, ceiling) do
    case Settings.get(key) do
      nil -> default
      value when is_integer(value) and value > 0 -> min(value, ceiling)
      _ -> 0
    end
  end

  defp check_signature(<<137, "PNG\r\n", 26, "\n", rest::binary>>, mime)
       when mime in [nil, "image/png"] do
    # Pillow's PNG verifier stops on IEND's type and omits its trailing CRC.
    if String.ends_with?(rest, <<0::32, "IEND", 0xAE426082::32>>),
      do: :ok,
      else: {:error, :invalid_image}
  end

  defp check_signature(<<255, 216, 255, _::binary>>, mime) when mime in [nil, "image/jpeg"],
    do: :ok

  defp check_signature(<<"RIFF", size::little-32, "WEBP", data::binary>>, mime)
       when mime in [nil, "image/webp"] and byte_size(data) + 4 == size,
       do: :ok

  defp check_signature(_, _), do: {:error, :invalid_image}

  # The worker pool bounds generated-image decodes. Uploads enter from HTTP and
  # require their own admission before writing a capture or starting a decoder.
  defp with_capacity("generated", fun), do: fun.()

  defp with_capacity("uploaded", fun) do
    slots = for i <- 1..2, do: {{__MODULE__, :upload, i}, self()}

    case Enum.find(slots, &:global.set_lock(&1, [node()], 0)) do
      nil ->
        {:error, :queue_full}

      lock ->
        try do
          fun.()
        after
          :global.del_lock(lock, [node()])
        end
    end
  end
end
