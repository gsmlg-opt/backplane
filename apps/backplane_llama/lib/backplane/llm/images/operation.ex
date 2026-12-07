defmodule Backplane.LLM.Images.Operation do
  @moduledoc false
  use Ecto.Schema
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "image_operations" do
    field :owner, :binary
    field :idempotency_key, :string, redact: true
    field :fingerprint, :binary
    field :authorization, :map, redact: true
    field :payload, :binary, redact: true
    field :action, :string
    field :route, :map
    field :input_ids, {:array, Ecto.UUID}
    field :relations, :map
    field :output_id, Ecto.UUID
    field :status, :string, default: "queued"
    field :submission_state, :string, default: "not_attempted"
    field :cancel_requested_at, :utc_datetime_usec
    field :lease_until, :utc_datetime_usec
    field :request_id, :string
    field :usage, :map
    field :error_code, :string
    field :expires_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end
end
