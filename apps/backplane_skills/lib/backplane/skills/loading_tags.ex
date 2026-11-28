defmodule Backplane.Skills.LoadingTags do
  @moduledoc "Tags that include published skills in the startup directory."

  alias Backplane.{Repo, Settings}
  alias Backplane.Settings.Setting

  @key "skills.always_return_tags"

  def key, do: @key

  @doc "Nil uses individual selections. An empty list makes every skill search-only."
  def get do
    case Repo.get(Setting, @key) do
      %Setting{value: %{"v" => tags}} when is_list(tags) -> Enum.filter(tags, &is_binary/1)
      _ -> nil
    end
  end

  def save(nil), do: Settings.set(@key, nil)

  def save(tags) when is_list(tags) do
    if Enum.all?(tags, &valid_tag?/1) do
      Settings.set(@key, tags |> Enum.uniq() |> Enum.sort())
    else
      {:error, :invalid_tags}
    end
  end

  def save(_tags), do: {:error, :invalid_tags}

  defp valid_tag?(tag) do
    is_binary(tag) and tag != "" and String.valid?(tag) and not String.contains?(tag, <<0>>)
  end
end
