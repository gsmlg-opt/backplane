defmodule Backplane.Plugins.Source do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset
  @primary_key {:id, Ecto.UUID, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]
  @min_interval_seconds 3_600

  def min_interval_seconds, do: @min_interval_seconds

  schema "plugin_sources" do
    field :name, :string
    field :url, :string
    field :outbound_proxy_id, :binary_id
    field :ref, :string, default: "HEAD"
    field :path, :string, default: ""
    field :kind, :string, default: "plugin"
    field :credential_name, :string
    field :auto_publish, :boolean, default: false
    field :priority, :integer, default: 100
    field :enabled, :boolean, default: true
    field :interval_seconds, :integer, default: @min_interval_seconds
    field :last_attempt_at, :utc_datetime_usec
    field :last_success_at, :utc_datetime_usec
    field :source_commit, :string
    field :status, :string, default: "pending"
    field :diagnostics, {:array, :map}, default: []
    timestamps()
  end

  def changeset(record, attrs) do
    record
    |> cast(
      attrs,
      ~w(name url ref path kind credential_name auto_publish enabled priority interval_seconds last_attempt_at last_success_at source_commit status diagnostics outbound_proxy_id)a
    )
    |> validate_required(~w(name url ref kind interval_seconds priority)a)
    |> validate_inclusion(:kind, ["plugin", "marketplace"])
    |> validate_number(:priority,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 2_147_483_647
    )
    |> validate_number(:interval_seconds, greater_than_or_equal_to: @min_interval_seconds)
    |> foreign_key_constraint(:outbound_proxy_id)
  end
end
