defmodule Backplane.Plugins.Sync.Input do
  @moduledoc "The latest successfully validated input per source entry. No credentials or archives are stored here."
  use Ecto.Schema
  import Ecto.Query
  alias Backplane.Plugins.{Plugin, Release}
  alias Backplane.Repo

  # Increment whenever package normalization or validation changes.
  @package_version 1
  @primary_key false
  schema "plugin_sync_inputs" do
    field :source_id, Ecto.UUID, primary_key: true
    field :identity, :string, primary_key: true
    field :input_digest, :binary
    field :release_id, Ecto.UUID
  end

  def lookup(source_id) do
    Repo.all(
      from(i in __MODULE__,
        join: r in Release,
        on: r.id == i.release_id,
        join: p in Plugin,
        on: p.id == r.plugin_id,
        where:
          i.source_id == ^source_id and i.source_id == p.source_id and
            p.identity == i.identity and not is_nil(r.artifact),
        select: {i.identity, {i.input_digest, i.release_id}}
      )
    )
    |> Map.new()
  end

  def key(source, entry, commit) do
    input =
      {@package_version, source.id, source.config_version, entry.identity, entry.url, commit,
       entry.path}

    :crypto.hash(:sha256, :erlang.term_to_binary(input))
  end

  def remember(source, identity, digest, release) do
    Repo.insert!(
      %__MODULE__{
        source_id: source.id,
        identity: identity,
        input_digest: digest,
        release_id: release.id
      },
      on_conflict: {:replace, [:input_digest, :release_id]},
      conflict_target: [:source_id, :identity]
    )
  end
end
