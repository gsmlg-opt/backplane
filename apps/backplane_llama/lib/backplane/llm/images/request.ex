defmodule Backplane.LLM.Images.Request do
  @moduledoc false
  alias Backplane.LLM.Images.Policy

  @common ~w(prompt idempotency_key model reference_images size quality background output_format client_reference)
  @edit ~w(target_asset_id mask_asset_id)
  @string_limits %{
    "model" => 256,
    "size" => 32,
    "quality" => 32,
    "background" => 32,
    "output_format" => 16,
    "client_reference" => 256
  }

  def normalize(action, args) when action in [:generate, :edit] and is_map(args) do
    with true <- Map.keys(args) -- (@common ++ if(action == :edit, do: @edit, else: [])) == [],
         true <- text?(args["prompt"], 32_768) and text?(args["idempotency_key"], 256),
         true <-
           Enum.all?(@string_limits, fn {k, n} ->
             not Map.has_key?(args, k) or text?(args[k], n)
           end),
         true <- action != :edit or uuid?(args["target_asset_id"]),
         true <- not Map.has_key?(args, "mask_asset_id") or uuid?(args["mask_asset_id"]),
         refs when is_list(refs) <- Map.get(args, "reference_images", []),
         true <-
           length(refs) <= Policy.limit("reference_limit", 5) and
             Enum.all?(refs, &reference?/1) do
      {:ok, Map.put(args, "reference_images", refs)}
    else
      _ -> {:error, :invalid_arguments}
    end
  end

  def normalize(_, _), do: {:error, :invalid_arguments}

  def relations(args),
    do: Map.take(args, ~w(target_asset_id reference_images mask_asset_id client_reference))

  def ids(args) do
    [
      args["target_asset_id"],
      args["mask_asset_id"] | Enum.map(args["reference_images"], & &1["asset_id"])
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  def fingerprint(action, args),
    do: :crypto.hash(:sha256, :erlang.term_to_binary({action, args}, [:deterministic]))

  def text?(v, n),
    do: is_binary(v) and byte_size(v) <= n and String.valid?(v) and String.trim(v) != ""

  def uuid?(v), do: is_binary(v) and byte_size(v) == 36 and match?({:ok, ^v}, Ecto.UUID.cast(v))

  defp reference?(%{"asset_id" => id, "role" => role} = ref),
    do: map_size(ref) == 2 and uuid?(id) and role in ["style", "content"]

  defp reference?(_), do: false
end
