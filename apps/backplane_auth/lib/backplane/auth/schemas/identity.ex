defmodule Backplane.Auth.Schemas.Identity do
  @moduledoc "Verified external identity bound to a canonical Backplane user."

  use Ecto.Schema
  import Ecto.Changeset

  alias Backplane.Accounts.AuthProvider
  alias Backplane.Auth.Schemas.User

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "auth_identities" do
    belongs_to :user, User
    belongs_to :provider, AuthProvider

    field :issuer, :string
    field :subject, :string
    field :email, :string
    field :name, :string
    field :verification_source, :string
    field :seen_at, :utc_datetime_usec

    timestamps()
  end

  @type t :: %__MODULE__{}

  def changeset(identity, attrs) do
    identity
    |> cast(attrs, [
      :user_id,
      :provider_id,
      :issuer,
      :subject,
      :email,
      :name,
      :verification_source,
      :seen_at
    ])
    |> validate_required([:user_id, :provider_id, :issuer, :subject])
    |> validate_length(:issuer, max: 2048)
    |> validate_length(:subject, max: 512)
    |> validate_length(:email, max: 320)
    |> validate_length(:name, max: 512)
    |> unique_constraint([:issuer, :subject])
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:provider_id)
  end
end
