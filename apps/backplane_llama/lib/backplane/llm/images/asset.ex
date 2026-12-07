defmodule Backplane.LLM.Images.Asset do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: false}
  schema "image_assets" do
    field :owner, :binary
    field :source, :string
    field :operation_id, Ecto.UUID
    field :descriptor, :map
    field :route, :map
    field :expires_at, :utc_datetime_usec
    field :purged_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end
end
