defmodule Backplane.LLM.Antigravity.Catalog do
  @moduledoc false

  alias Backplane.AiProtocol.Antigravity

  # The native models map also contains tab completion, image generation,
  # legacy aliases and internal routing targets. Only agentModelSorts describes
  # the picker. Older servers returned just the map.
  def models(document) do
    case Antigravity.models(document) do
      models when is_map(models) and map_size(models) > 0 ->
        select_models(document, models)

      _ ->
        {:error, :empty_model_list}
    end
  end

  defp select_models(%{"agentModelSorts" => sorts} = document, models) do
    with {:ok, groups} <- collect(sorts, "groups"),
         {:ok, ids} <- collect(groups, "modelIds"),
         true <- Enum.all?(ids, &(is_binary(&1) and is_map(models[&1]))) do
      families = families(document["groupedModels"])

      selected =
        ids
        |> Enum.uniq()
        |> Enum.with_index(fn id, index ->
          selection = Map.put(Map.get(families, id, %{}), "position", index)
          {id, models[id], selection}
        end)

      {:ok, selected}
    else
      _ -> {:error, :invalid_model_list}
    end
  end

  defp select_models(_document, models) do
    {:ok, Enum.map(models, fn {id, metadata} -> {id, metadata, nil} end)}
  end

  # Partial lists must not cause the next reconciliation to prune valid models.
  defp collect(items, field) do
    if is_list(items) and items != [] and
         Enum.all?(items, &(is_map(&1) and is_list(&1[field]) and &1[field] != [])) do
      {:ok, Enum.flat_map(items, & &1[field])}
    else
      {:error, :invalid_model_list}
    end
  end

  defp families(grouped) when is_map(grouped) do
    for {family, %{"displayName" => name, "supportedThinkingLevels" => levels}} <- grouped,
        is_binary(name) and name != "" and is_list(levels),
        {%{"thinkingSuffix" => suffix}, index} <- Enum.with_index(levels),
        is_binary(suffix),
        into: %{} do
      {family <> "-" <> suffix, %{"family" => family, "displayName" => name, "level" => index}}
    end
  end

  defp families(_grouped), do: %{}
end
