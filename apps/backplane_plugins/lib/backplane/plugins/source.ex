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
    field :repository_credentials, :map, default: %{}, redact: true
    field :sync_paused, :boolean, default: false
    field :config_version, :integer, read_after_writes: true
    field :failure_count, :integer, read_after_writes: true
    field :next_retry_at, :utc_datetime_usec, read_after_writes: true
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
      decode_credentials(attrs),
      ~w(name url ref path kind credential_name repository_credentials sync_paused auto_publish
         enabled priority interval_seconds last_attempt_at last_success_at source_commit status
         diagnostics outbound_proxy_id)a
    )
    |> validate_required(
      ~w(name url ref kind interval_seconds priority sync_paused repository_credentials)a
    )
    |> validate_change(:repository_credentials, &validate_credentials/2)
    |> validate_inclusion(:kind, ["plugin", "marketplace"])
    |> validate_number(:priority,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 2_147_483_647
    )
    |> validate_number(:interval_seconds, greater_than_or_equal_to: @min_interval_seconds)
    |> foreign_key_constraint(:outbound_proxy_id)
  end

  defp decode_credentials(attrs) do
    key =
      if Map.has_key?(attrs, :repository_credentials),
        do: :repository_credentials,
        else: "repository_credentials"

    case Map.fetch(attrs, key) do
      {:ok, ""} ->
        Map.put(attrs, key, %{})

      {:ok, json} when is_binary(json) ->
        case Formata.JSON.decode(json) do
          {:ok, mapping} when is_map(mapping) -> Map.put(attrs, key, mapping)
          _ -> attrs
        end

      _ ->
        attrs
    end
  end

  defp validate_credentials(field, mapping) do
    valid? = fn {url, name} ->
      Backplane.Plugins.Git.validate_url(url, []) == :ok and is_binary(name) and
        byte_size(name) in 1..255 and String.trim(name) == name and
        not Regex.match?(~r/[[:cntrl:]]/, name)
    end

    if map_size(mapping) <= 256 and Enum.all?(mapping, valid?),
      do: [],
      else: [{field, "must map HTTPS repository URLs to credential names"}]
  end
end
