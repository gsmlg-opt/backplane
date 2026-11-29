defmodule Backplane.Auth.Schemas.LoginTransaction do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "auth_login_transactions" do
    field :digest, :binary
    field :binding, :binary
    field :authorization_id, :binary_id
    field :user_id, :binary_id
    field :session_id, :binary_id
    field :return_to, :string
    field :security_version, :integer
    field :stage, :string
    field :primary_authenticated_at, :utc_datetime_usec
    field :primary_method, :string
    field :expires_at, :utc_datetime_usec
    field :attempts, :integer, default: 0
  end
end
