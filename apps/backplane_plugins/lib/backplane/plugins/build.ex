defmodule Backplane.Plugins.Build do
  @moduledoc "One logical composition of a release. Equal package bytes can have different inputs."
  use Ecto.Schema

  defmodule Input do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "plugin_build_inputs" do
      field :build_id, Ecto.UUID, primary_key: true
      field :path, :string, primary_key: true
      field :skill_id, :string
      field :revision, :string
      field :artifact_digest, :string
      field :kind, :string
      field :evidence, :string
    end
  end

  @primary_key {:id, Ecto.UUID, autogenerate: true}
  schema "plugin_builds" do
    field :release_id, Ecto.UUID
    field :base_release_id, Ecto.UUID
    field :base_build_id, Ecto.UUID
    field :fingerprint, :string
    field :provenance, :map
    field :original, :boolean
    has_many :inputs, Input, preload_order: [asc: :path]
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
