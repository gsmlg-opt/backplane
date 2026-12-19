defmodule Backplane.Plugins.Revocation do
  @moduledoc "Durable disable request, keyed by the retired installation UUID."
  use Ecto.Schema
  @primary_key {:id, Ecto.UUID, autogenerate: false}
  @timestamps_opts [type: :utc_datetime_usec]
  schema "plugin_revocations" do
    field :target, :string
    field :plugin_id, Ecto.UUID
    field :generation, :integer
    field :status, :string, default: "pending"
    timestamps()
  end
end
