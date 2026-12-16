defmodule Backplane.Skills.AgentMcpServer do
  @moduledoc """
  Ecto schema for MCP server definitions that host agents should run.

  Supports both HTTP and stdio transports. When `global` is true,
  the config applies to all connected agents.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}
  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "agent_mcp_servers" do
    field(:global, :boolean, default: true)
    field(:host_ids, {:array, :binary_id}, virtual: true, default: [])
    field(:name, :string)
    field(:prefix, :string)
    field(:transport, :string, default: "http")
    field(:url, :string)
    field(:command, :string)
    field(:args, {:array, :string}, default: [])
    field(:env, :map, default: %{})
    field(:enabled, :boolean, default: true)

    timestamps()
  end

  @required_fields ~w(name prefix transport)a
  @optional_fields ~w(global host_ids url command args env enabled)a

  @doc "Changeset for creating or updating an agent MCP server config."
  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(server, attrs) do
    server
    |> cast(scope_attrs(attrs), @required_fields ++ @optional_fields)
    |> validate_required([:global | @required_fields])
    |> validate_inclusion(:transport, ~w(http stdio))
    |> validate_format(:prefix, ~r/\A[a-zA-Z0-9_.-]+\z/)
    |> validate_exclusion(:prefix, ~w(memory cdp day math host_agent))
    |> validate_transport_fields()
    |> validate_scope()
  end

  defp scope_attrs(attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    cond do
      Map.has_key?(attrs, "host_ids") ->
        Map.put_new(attrs, "global", false)

      Map.has_key?(attrs, "host_id") ->
        ids = List.wrap(attrs["host_id"])
        Map.merge(attrs, %{"global" => ids == [], "host_ids" => ids})

      true ->
        attrs
    end
  end

  defp validate_scope(changeset) do
    cond do
      get_field(changeset, :global) ->
        put_change(changeset, :host_ids, [])

      get_field(changeset, :host_ids) in [nil, []] ->
        if orphan_toggle?(changeset),
          do: changeset,
          else: add_error(changeset, :host_ids, "select at least one host")

      true ->
        update_change(changeset, :host_ids, &Enum.uniq/1)
    end
  end

  defp orphan_toggle?(%{
         data: %{__meta__: %{state: :loaded}, global: false, host_ids: []},
         params: params
       }),
       do: Map.keys(params) == ["enabled"]

  defp orphan_toggle?(_changeset), do: false

  defp validate_transport_fields(changeset) do
    case get_field(changeset, :transport) do
      "http" -> changeset |> validate_required([:url]) |> validate_change(:url, &validate_url/2)
      "stdio" -> validate_required(changeset, [:command])
      _ -> changeset
    end
  end

  defp validate_url(:url, url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        []

      _ ->
        [url: "must be an HTTP or HTTPS URL"]
    end
  end
end
