defmodule Backplane.Auth.Schemas.AuthorizationTransaction do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "auth_authorization_transactions" do
    field :digest, :binary
    field :binding, :binary
    field :params, :map
    field :user_id, :binary_id
    field :session_id, :binary_id
    field :displayed_policy, :binary
    field :effective_scope, :string
    field :expires_at, :utc_datetime_usec
  end
end
