defmodule Backplane.Embedding.ServiceModel do
  @moduledoc """
  Verified sizes for a native Embeddings service. A service may be moved to a
  different provider or accept arbitrary client-supplied model IDs. A lookup
  is read-only, including for a newly selected model.
  """

  use Ecto.Schema
  import Ecto.Query

  alias Backplane.LLM.OpenAI.Service
  alias Backplane.Repo

  @primary_key false
  schema "embedding_service_models" do
    field :service_id, :binary_id, primary_key: true
    field :provider_id, :binary_id, primary_key: true
    field :model, :string, primary_key: true
    field :native_dimensions, :integer
    field :output_dimensions, :integer
    field :service_updated_at, :utc_datetime_usec, virtual: true
    timestamps(type: :utc_datetime_usec)
  end

  def fetch(%{service: service, raw_model: raw}) do
    attrs = [service_id: service.id, provider_id: service.provider_id, model: raw]
    row = Repo.get_by(__MODULE__, attrs) || struct!(__MODULE__, attrs)
    %{row | service_updated_at: service.updated_at}
  end

  def key(model), do: "service:#{model.service_id}:#{model.provider_id}:#{model.model}"

  # Lock only for the local write, never during inference. A delayed probe must
  # not undo a newer size override, a service edit or a service replacement.
  def save(model, requested, native) do
    Repo.transaction(fn ->
      service =
        from s in Service,
          where: s.id == ^model.service_id and s.provider_id == ^model.provider_id,
          where:
            s.updated_at == ^model.service_updated_at and s.enabled and s.kind == :embeddings,
          lock: "FOR SHARE"

      if Repo.one(service) do
        persist(model, requested, native)
      else
        Repo.rollback(:embedding_model_changed)
      end
    end)
  end

  defp persist(%{updated_at: nil} = model, requested, native) do
    now = DateTime.utc_now()

    attrs =
      model
      |> Map.take([:service_id, :provider_id, :model])
      |> Map.merge(%{
        native_dimensions: native,
        output_dimensions: requested,
        inserted_at: now,
        updated_at: now
      })

    Repo.insert_all(__MODULE__, [attrs], on_conflict: :nothing)
  end

  defp persist(model, requested, native) do
    from(m in __MODULE__,
      where: m.service_id == ^model.service_id and m.provider_id == ^model.provider_id,
      where: m.model == ^model.model and m.updated_at == ^model.updated_at
    )
    |> Repo.update_all(
      set: [
        native_dimensions: native,
        output_dimensions: requested,
        updated_at: DateTime.utc_now()
      ]
    )
  end
end
