defmodule Backplane.Memory.Embedding.Profile do
  @moduledoc """
  A single snapshot of the selected embedding route and its output policy.
  Only an explicit, provider-verified override is sent on the wire. An observed
  native size is useful for backfill, but must never pin a provider's default.
  """

  alias Backplane.Embedding
  alias Backplane.Memory.Embedding.Client

  @sample ["Embedding size check"]

  defstruct [:name, :key, :model, :override, :dimensions]

  def current do
    case Client.model() do
      nil -> nil
      name -> resolve(name)
    end
  end

  def resolve(name) do
    case Embedding.routed_model(name) do
      nil ->
        # Explicit routes outside the registry still use the provider default.
        %__MODULE__{name: name, key: name}

      model ->
        # A rename and a replacement registered under the old name both
        # invalidate vectors, even if the output length happens to agree.
        %__MODULE__{
          name: name,
          key: identity(model, name),
          model: model,
          override: model.output_dimensions,
          dimensions: model.output_dimensions || model.native_dimensions
        }
    end
  end

  defp identity(%Embedding.ServiceModel{} = model, _name), do: Embedding.ServiceModel.key(model)
  defp identity(%Embedding.Model{} = model, name), do: model.id <> ":" <> name

  def audit_id(%{model: %Embedding.ServiceModel{service_id: id}}), do: id
  def audit_id(%{model: %Embedding.Model{id: id}}), do: id

  def embed(profile, texts, mode) do
    with {:ok, [first | _] = vectors} <-
           Client.embed(texts, mode, model: profile.name, dimensions: profile.override),
         :ok <- still_selected(profile),
         :ok <- observe_native(profile, length(first)) do
      {:ok, vectors}
    end
  end

  defp observe_native(%{model: nil}, _), do: :ok
  defp observe_native(%{dimensions: size}, size), do: :ok

  defp observe_native(%{model: model, override: nil}, size),
    do: Embedding.set_dimensions(model, nil, size)

  def check(profile) do
    with {:ok, [_]} <- embed(profile, @sample, :document), do: :ok
  end

  @doc "Check a candidate size with synthetic input before enabling it for Memory."
  def verify_and_save(%{model: %{} = model} = profile, requested) do
    with {:ok, [vector]} <-
           Client.embed(@sample, :document, model: profile.name, dimensions: requested),
         :ok <- still_selected(profile) do
      Embedding.set_dimensions(model, requested, length(vector))
    else
      {:error, {:llm_proxy_error, status}} when status in [400, 422] and is_integer(requested) ->
        {:error, {:unsupported_dimensions, requested, status}}

      error ->
        error
    end
  end

  defp still_selected(%{key: key, override: override}) do
    case current() do
      %{key: ^key, override: ^override} -> :ok
      _ -> {:error, :embedding_model_changed}
    end
  end
end
