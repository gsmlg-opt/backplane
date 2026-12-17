defmodule Backplane.Embedding.Model do
  @moduledoc """
  Embedding model exposed by an embedding-only provider.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Backplane.Embedding.Provider

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]

  schema "embedding_models" do
    field(:model, :string)
    field(:display_name, :string)
    field(:enabled, :boolean, default: true)
    field(:metadata, :map, default: %{})
    field(:native_dimensions, :integer)
    field(:output_dimensions, :integer)

    belongs_to(:provider, Provider, type: :binary_id)

    timestamps()
  end

  @required_fields ~w(provider_id model)a
  @optional_fields ~w(display_name enabled metadata)a

  @doc "Changeset for creating or updating an embedding model."
  def changeset(model, attrs) do
    model
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_metadata()
    |> reset_dimensions_on_rename()
    |> foreign_key_constraint(:provider_id)
    |> unique_constraint([:provider_id, :model])
  end

  defp reset_dimensions_on_rename(changeset) do
    if changeset.data.id && changed?(changeset, :model) do
      # An open edit form can predate discovery or an override on the old model.
      changeset
      |> force_change(:native_dimensions, nil)
      |> force_change(:output_dimensions, nil)
    else
      changeset
    end
  end

  defp validate_metadata(changeset) do
    validate_change(changeset, :metadata, fn
      :metadata, metadata when is_map(metadata) -> []
      :metadata, _metadata -> [metadata: "must be a map"]
    end)
  end
end
