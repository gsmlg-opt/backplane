defmodule Backplane.Settings.Credential do
  @moduledoc "Ecto schema for the credentials table."

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]

  schema "credentials" do
    field :name, :string
    field :kind, :string
    field :encrypted_value, :binary, redact: true
    field :metadata, :map, default: %{}
    field :outbound_proxy_id, :binary_id

    timestamps()
  end

  @type t :: %__MODULE__{}

  @valid_kinds ~w(llm upstream service admin script custom)

  def changeset(credential, attrs) do
    credential
    |> cast(attrs, [:name, :kind, :encrypted_value, :metadata, :outbound_proxy_id])
    |> validate_required([:name, :kind, :encrypted_value])
    |> validate_inclusion(:kind, @valid_kinds)
    |> foreign_key_constraint(:outbound_proxy_id)
    |> unique_constraint(:name)
  end
end
