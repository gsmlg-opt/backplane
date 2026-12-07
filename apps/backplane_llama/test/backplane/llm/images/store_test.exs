defmodule Backplane.LLM.Images.StoreTest do
  use ExUnit.Case, async: false

  alias Backplane.LLM.Images.Store

  @moduletag :tmp_dir
  @fixtures Path.expand("../../../fixtures/images", __DIR__)
  @upload %{"source" => "uploaded"}
  @generated %{"source" => "generated", "request_id" => "req-123", "usage" => nil}

  setup %{tmp_dir: root} do
    configure("image.storage_dir", root)
    :ok
  end

  test "decodes each static format, retains original bytes and exposes real preview metadata" do
    for {filename, mime, alpha} <- [
          {"alpha.png", "image/png", true},
          {"opaque.jpg", "image/jpeg", false},
          {"alpha.webp", "image/webp", true}
        ] do
      bytes = fixture(filename)
      id = Ecto.UUID.generate()
      assert {:ok, descriptor} = Store.publish(id, bytes, mime, @upload)
      assert descriptor["asset_id"] == id
      assert {descriptor["width"], descriptor["height"]} == {3, 2}
      assert descriptor["mime_type"] == mime
      assert descriptor["has_alpha"] == alpha
      assert descriptor["has_transparency"] == alpha
      assert descriptor["byte_size"] == byte_size(bytes)
      assert descriptor["sha256"] == hash(bytes)
      assert {:ok, ^bytes} = Store.read(id, :original)

      assert {:ok, preview_bytes} = Store.read(id, :preview)
      preview = descriptor["preview"]
      assert preview["mime_type"] == if(alpha, do: "image/png", else: "image/jpeg")
      assert preview["sha256"] == hash(preview_bytes)
      assert preview["byte_size"] == byte_size(preview_bytes)
      assert {:ok, ^descriptor} = Store.recover(id)
    end
  end

  test "recovers a captured original after interruption before atomic result publication", %{
    tmp_dir: root
  } do
    id = Ecto.UUID.generate()
    bytes = fixture("alpha.png")
    # The media process failed to start after the upstream bytes were captured.
    previous = System.get_env("BACKPLANE_IMAGE_PYTHON")
    on_exit(fn -> restore_python(previous) end)
    System.put_env("BACKPLANE_IMAGE_PYTHON", Path.join(root, "missing-python"))

    assert {:error, :image_service_unconfigured} = Store.publish(id, bytes, nil, @generated)
    assert {:error, :asset_not_found} = Store.read(id, :original)
    assert {:error, :asset_not_found} = Store.read(id, :preview)
    restore_python(previous)

    assert {:ok, recovered} = Store.recover(id)
    assert recovered["metadata"] == @generated
    assert {:ok, ^bytes} = Store.read(id, :original)
    assert {:ok, ^recovered} = Store.recover(id)
  end

  test "concurrent publication of identical captured bytes produces one immutable descriptor" do
    id = Ecto.UUID.generate()
    image = fixture("alpha.png")
    tasks = for _ <- 1..2, do: Task.async(fn -> Store.publish(id, image, nil, @generated) end)
    assert [{:ok, descriptor}, {:ok, descriptor}] = Enum.map(tasks, &Task.await(&1, 10_000))
    assert {:ok, ^descriptor} = Store.recover(id)
    assert {:ok, ^image} = Store.read(id, :original)
  end

  test "conflicting publication preserves the first image and its recovery metadata" do
    id = Ecto.UUID.generate()
    original = fixture("alpha.png")
    assert {:ok, descriptor} = Store.publish(id, original, nil, @generated)
    assert {:ok, ^descriptor} = Store.publish(id, original, nil, @generated)
    assert {:error, :storage_failure} = Store.publish(id, fixture("opaque.jpg"), nil, @generated)
    assert {:ok, ^original} = Store.read(id, :original)
    assert {:ok, ^descriptor} = Store.recover(id)
  end

  test "rejects wrong signatures, MIME mismatches, animation and a truncated image" do
    for {bytes, mime} <- [
          {"<svg/>", "image/png"},
          {fixture("alpha.png"), "image/jpeg"},
          {fixture("alpha.png"), "application/octet-stream"},
          {fixture("two_frames.png"), "image/png"},
          {binary_part(fixture("alpha.png"), 0, 42), "image/png"},
          {binary_part(fixture("alpha.png"), 0, byte_size(fixture("alpha.png")) - 1), "image/png"}
        ] do
      id = Ecto.UUID.generate()
      assert {:error, :invalid_image} = Store.publish(id, bytes, mime, @upload)
      assert {:error, :asset_not_found} = Store.read(id, :original)
    end
  end

  test "preflight rejects invalid processing budgets and recovers immediately when repaired" do
    for key <- ["image.max_pixels", "image.preview_max_bytes", "image.output_max_bytes"] do
      valid = Backplane.Settings.get(key)
      configure(key, 0)
      assert {:error, :image_service_unconfigured} = Store.preflight()
      :ets.insert(:backplane_settings, {key, "invalid"})
      assert {:error, :image_service_unconfigured} = Store.preflight()
      :ets.insert(:backplane_settings, {key, valid})
      assert :ok = Store.preflight()
    end

    # A positive budget can still be smaller than any representable image.
    :ets.insert(:backplane_settings, {"image.preview_max_bytes", 4})
    assert {:error, :image_service_unconfigured} = Store.preflight()
    :ets.insert(:backplane_settings, {"image.preview_max_bytes", 512})
    assert :ok = Store.preflight()
  end

  test "upload byte, generated byte, pixel and encoded preview budgets are independent" do
    configure("image.upload_max_bytes", 50)
    configure("image.output_max_bytes", 1_000)
    configure("image.max_pixels", 1_300)
    configure("image.preview_max_bytes", 350)
    wide = fixture("wide.png")

    assert {:error, :payload_too_large} = Store.publish(Ecto.UUID.generate(), wide, nil, @upload)
    assert {:ok, descriptor} = Store.publish(Ecto.UUID.generate(), wide, nil, @generated)
    assert descriptor["width"] == 1_300
    assert descriptor["preview"]["width"] <= 1_024
    assert {:ok, preview} = Store.read(descriptor["asset_id"], :preview)
    assert byte_size(Base.encode64(preview)) <= 350
    assert {:ok, ^wide} = Store.read(descriptor["asset_id"], :original)

    :ets.insert(:backplane_settings, {"image.max_pixels", 5})

    assert {:error, :payload_too_large} =
             Store.publish(Ecto.UUID.generate(), fixture("alpha.png"), nil, @generated)
  end

  test "recovery and download detect damaged bytes; deletion is isolated and repeatable", %{
    tmp_dir: root
  } do
    id = Ecto.UUID.generate()
    bytes = fixture("alpha.png")
    assert {:ok, _} = Store.publish(id, bytes, nil, @upload)
    [file] = Path.wildcard(Path.join(root, "objects-v1/*/*/input/original"))
    File.write!(file, :binary.copy("x", byte_size(bytes)))
    assert {:error, :storage_failure} = Store.read(id, :original)
    assert {:error, :storage_failure} = Store.recover(id)
    assert {:error, :invalid_arguments} = Store.delete("../original")
    assert File.exists?(file)
    assert :ok = Store.delete(id)
    assert :ok = Store.delete(id)
    assert {:error, :asset_not_found} = Store.read(id, :preview)
  end

  defp fixture(name), do: File.read!(Path.join(@fixtures, name))
  defp hash(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  defp restore_python(nil), do: System.delete_env("BACKPLANE_IMAGE_PYTHON")
  defp restore_python(path), do: System.put_env("BACKPLANE_IMAGE_PYTHON", path)

  defp configure(key, value) do
    previous = :ets.lookup(:backplane_settings, key)
    :ets.insert(:backplane_settings, {key, value})

    on_exit(fn ->
      if previous == [],
        do: :ets.delete(:backplane_settings, key),
        else: :ets.insert(:backplane_settings, previous)
    end)
  end
end
