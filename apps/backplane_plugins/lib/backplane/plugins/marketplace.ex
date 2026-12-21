defmodule Backplane.Plugins.Marketplace do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  defmodule Entry do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "plugin_marketplace_entries" do
      field :marketplace_id, Ecto.UUID, primary_key: true
      field :release_id, Ecto.UUID, primary_key: true
      field :follow_latest, :boolean, default: false
    end
  end

  @primary_key {:id, Ecto.UUID, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]
  schema "plugin_marketplaces" do
    field :slug, :string
    field :release_ids, {:array, Ecto.UUID}, virtual: true, default: []
    field :pins, {:array, :map}, virtual: true
    has_many :entries, Entry
    timestamps()
  end

  def changeset(record, attrs) do
    fields = if record.id, do: [:release_ids], else: [:slug, :release_ids]

    record
    |> cast(attrs, fields)
    |> validate_required(:slug)
    |> validate_length(:slug, max: 64)
    |> validate_format(:slug, ~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/)
    |> unique_constraint(:slug)
  end
end
