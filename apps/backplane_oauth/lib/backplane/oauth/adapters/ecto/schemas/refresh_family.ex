defmodule Backplane.Oauth.Ecto.RefreshFamily do
  @moduledoc """
  Database authority for a single rotating OAuth refresh lineage.

  The family is locked before its token rows during rotation and revocation.
  """

  use Ecto.Schema

  import Backplane.Oauth.Config, only: [repo: 0]
  import Ecto.Changeset
  import Ecto.Query

  alias Backplane.Oauth.Config
  alias Backplane.Oauth.Ecto.{Client, Exchange, Token}

  @primary_key {:id, Ecto.UUID, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts type: :utc_datetime_usec
  schema "oauth_refresh_families" do
    belongs_to(:client, Client)
    field(:sub, :string)
    field(:generation, :integer, default: 0)
    field(:expires_at, :utc_datetime_usec)
    field(:idle_expires_at, :utc_datetime_usec)
    field(:revoked_at, :utc_datetime_usec)
    timestamps()
  end

  @doc false
  def create(%Backplane.Oauth.Client{} = client, sub) do
    now = DateTime.utc_now()

    %__MODULE__{}
    |> change(
      client_id: client.id,
      sub: sub,
      expires_at: DateTime.add(now, Config.refresh_family_max_ttl(), :second),
      idle_expires_at: DateTime.add(now, client.refresh_token_ttl, :second)
    )
    |> repo().insert()
  end

  @doc false
  def lock(id) do
    __MODULE__
    |> where(id: ^id)
    |> lock("FOR UPDATE")
    |> repo().one()
  end

  @doc "Checks durable revocation and both expiry deadlines of a family."
  def active?(%__MODULE__{
        revoked_at: nil,
        expires_at: absolute_expiry,
        idle_expires_at: idle_expiry
      }) do
    now = DateTime.utc_now()
    DateTime.after?(absolute_expiry, now) and DateTime.after?(idle_expiry, now)
  end

  def active?(%__MODULE__{}), do: false

  def active?(id) when is_binary(id) do
    case repo().get(__MODULE__, id) do
      %__MODULE__{} = family -> active?(family)
      nil -> false
    end
  end

  def active?(nil), do: false

  @doc false
  def advance(%__MODULE__{} = family, %Backplane.Oauth.Client{} = client) do
    family
    |> change(
      generation: family.generation + 1,
      idle_expires_at: DateTime.add(DateTime.utc_now(), client.refresh_token_ttl, :second)
    )
    |> repo().update()
  end

  @doc "Revokes an individual family and all its access and refresh tokens."
  def revoke(id) do
    Exchange.transaction(fn ->
      case lock(id) do
        %__MODULE__{} = family ->
          with :ok <- revoke_locked(family), do: {:ok, :revoked}

        nil ->
          {:error, :not_found}
      end
    end)
  end

  @doc false
  def revoke_locked(%__MODULE__{revoked_at: %DateTime{}}), do: :ok

  def revoke_locked(%__MODULE__{id: id} = family) do
    now = DateTime.utc_now()

    with {:ok, _family} <- family |> change(revoked_at: now) |> repo().update() do
      Token
      |> where(family_id: ^id)
      |> where([token], is_nil(token.revoked_at))
      |> repo().update_all(set: [revoked_at: now])

      :ok
    end
  end
end
