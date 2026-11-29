defmodule Backplane.Auth.Schemas.FederationAttempt do
  @moduledoc false

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "auth_federation_attempts" do
    belongs_to :provider, Backplane.Accounts.AuthProvider
    belongs_to :user, Backplane.Auth.Schemas.User
    belongs_to :session, Backplane.Auth.Schemas.Session

    field :provider_revision, :utc_datetime_usec
    field :state_digest, :binary, redact: true
    field :continuation_digest, :binary, redact: true
    field :browser_binding, :binary, redact: true
    field :nonce, :string, redact: true
    field :payload, :binary, redact: true
    field :purpose, :string
    field :stage, :string
    field :expires_at, :utc_datetime_usec
  end
end
