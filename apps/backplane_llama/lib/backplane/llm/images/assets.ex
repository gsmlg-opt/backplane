defmodule Backplane.LLM.Images.Assets do
  @moduledoc false
  import Ecto.Query
  alias Backplane.Repo
  alias Backplane.LLM.Images.{Asset, Operation, Policy, Request, Store}

  def upload(bytes, mime, auth) do
    with {:ok, owner} <- Policy.authorize(auth, :upload_asset),
         true <- is_binary(bytes) and byte_size(bytes) <= Store.upload_limit() do
      id = Ecto.UUID.generate()
      # Reserve a durable row before touching the volume. Cleanup can find files
      # even if the process dies between publishing bytes and storing metadata.
      reserve = row(id, owner, "uploaded", nil, nil, %{})

      with {:ok, asset} <- Repo.insert(reserve) do
        case Store.publish(id, bytes, mime, %{"source" => "uploaded"}) do
          {:ok, descriptor} ->
            record = Repo.update!(Ecto.Changeset.change(asset, descriptor: descriptor))
            {:ok, describe(record)}

          {:error, reason} ->
            if Store.delete(id) == :ok, do: Repo.delete!(asset)
            {:error, reason}
        end
      end
    else
      false -> {:error, :payload_too_large}
      error -> error
    end
  end

  def read(id, variant, auth, max_bytes \\ :infinity)

  def read(id, variant, auth, max_bytes) when variant in [:original, :preview] do
    with {:ok, owner} <- Policy.authorize(auth, :read_asset),
         {:ok, asset} <- fetch(id, owner),
         :ok <- allowed_route(auth, asset),
         descriptor = variant_descriptor(asset, variant),
         :ok <- within_limit(descriptor["byte_size"], max_bytes),
         {:ok, bytes} <- Store.read(id, variant),
         :ok <- within_limit(byte_size(bytes), max_bytes) do
      {:ok, descriptor, bytes}
    end
  end

  def read(_, _, _, _), do: {:error, :invalid_arguments}

  defp variant_descriptor(asset, :original), do: describe(asset)
  defp variant_descriptor(asset, :preview), do: describe(asset)["preview"]

  defp within_limit(_, :infinity), do: :ok
  defp within_limit(n, max) when is_integer(n) and is_integer(max) and n <= max, do: :ok
  defp within_limit(_, _), do: {:error, :payload_too_large}

  def fetch(id, owner, lock \\ false) do
    with true <- Request.uuid?(id),
         query = from(a in Asset, where: a.id == ^id and a.owner == ^owner),
         %Asset{descriptor: %{"sha256" => _}} = asset <-
           Repo.one(if(lock, do: from(a in query, lock: "FOR SHARE"), else: query)) do
      if DateTime.after?(asset.expires_at, DateTime.utc_now()) and is_nil(asset.purged_at),
        do: {:ok, asset},
        else: {:error, :asset_expired}
    else
      _ -> {:error, :asset_not_found}
    end
  end

  def validate_inputs([], _owner, _auth), do: :ok

  def validate_inputs(ids, owner, auth) do
    with {:ok, ^owner} <- Policy.authorize(auth, :read_asset) do
      Enum.reduce_while(ids, :ok, fn id, _ ->
        with {:ok, asset} <- fetch(id, owner, true), :ok <- allowed_route(auth, asset) do
          {:cont, :ok}
        else
          error -> {:halt, error}
        end
      end)
    end
  end

  def inputs(%Operation{input_ids: ids, relations: rel, owner: owner}, auth) do
    with :ok <- validate_inputs(ids, owner, auth) do
      Enum.reduce_while(ids, {:ok, %{}}, fn id, {:ok, found} ->
        with {:ok, asset} <- fetch(id, owner), {:ok, bytes} <- Store.read(id, :original) do
          d = asset.descriptor

          media = %{
            bytes: bytes,
            mime_type: d["mime_type"],
            width: d["width"],
            height: d["height"],
            has_alpha: d["has_alpha"],
            has_transparency: d["has_transparency"]
          }

          {:cont, {:ok, Map.put(found, id, media)}}
        else
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, media} ->
          {:ok,
           %{
             target: media[rel["target_asset_id"]],
             mask: media[rel["mask_asset_id"]],
             references:
               Enum.map(
                 rel["reference_images"],
                 &%{role: &1["role"], media: media[&1["asset_id"]]}
               )
           }}

        error ->
          error
      end
    end
  end

  defp allowed_route(_, %Asset{route: nil}), do: :ok
  defp allowed_route(auth, asset), do: Policy.model(auth, asset.route)

  def insert_output(op, descriptor) do
    row(op.output_id, op.owner, "generated", op.id, op.route, descriptor)
    |> Repo.insert!(on_conflict: :nothing, conflict_target: :id)
  end

  defp row(id, owner, source, operation_id, route, descriptor) do
    %Asset{
      id: id,
      owner: owner,
      source: source,
      operation_id: operation_id,
      route: route,
      descriptor: descriptor,
      expires_at: DateTime.add(DateTime.utc_now(), Policy.retention_days("asset_days"), :day)
    }
  end

  def describe(asset) do
    base = "backplane-image://assets/#{asset.id}/"
    d = asset.descriptor
    safe = Map.take(d, ~w(width height mime_type byte_size sha256))

    safe
    |> Map.merge(%{
      "asset_id" => asset.id,
      "uri" => base <> "original",
      "created_at" => DateTime.to_iso8601(asset.inserted_at),
      "expires_at" => DateTime.to_iso8601(asset.expires_at),
      "generation_id" => get_in(d, ["metadata", "generation_id"]),
      "preview" =>
        Map.merge(
          Map.take(d["preview"] || %{}, ~w(width height mime_type byte_size sha256)),
          %{"asset_id" => asset.id, "uri" => base <> "preview"}
        )
    })
  end

  def cleanup(now) do
    Repo.transact(fn ->
      # Admission also locks input rows, so cleanup cannot pass a concurrent reference check.
      rows =
        Repo.all(
          from a in Asset,
            as: :asset,
            where: is_nil(a.purged_at) and a.expires_at <= ^now,
            order_by: a.expires_at,
            limit: 32,
            lock: "FOR UPDATE SKIP LOCKED",
            where:
              not exists(
                from o in Operation,
                  where:
                    o.status in ["queued", "submitting", "running", "cancel_requested"] and
                      fragment("? = ANY(?)", parent_as(:asset).id, o.input_ids)
              )
        )

      Enum.each(rows, fn asset ->
        result = Store.delete(asset.id)

        :telemetry.execute(
          [:backplane, :image, :asset_cleanup],
          %{bytes: asset.descriptor["byte_size"] || 0},
          %{asset_id: asset.id, result: if(result == :ok, do: :deleted, else: :storage_failure)}
        )

        if result == :ok do
          Repo.update!(Ecto.Changeset.change(asset, purged_at: now))
        end
      end)

      {:ok, length(rows)}
    end)
  end
end
