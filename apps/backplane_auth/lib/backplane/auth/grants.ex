defmodule Backplane.Auth.Grants do
  @moduledoc "Account-owned consent and durable authorization versions for codes and tokens."
  import Ecto.Query
  alias Backplane.Auth.{Accounts, Audit, OAuth, Resources}
  alias Backplane.Auth.Schemas.User
  alias Backplane.Oauth.Ecto.Client
  alias Backplane.Repo

  defmodule Grant do
    @moduledoc false
    use Ecto.Schema
    @primary_key {:id, :binary_id, autogenerate: true}
    schema "auth_grants" do
      field :user_id, :binary_id
      field :client_id, :binary_id
      field :client_name, :string, virtual: true
      field :resource, :string
      field :scopes, {:array, :string}
      field :revision, :integer, default: 1
      field :revoked_at, :utc_datetime_usec
    end
  end

  defmodule Snapshot do
    @moduledoc false
    use Ecto.Schema
    @primary_key {:token_id, :binary_id, autogenerate: false}
    schema "auth_token_snapshots" do
      field :grant_id, :binary_id
      field :grant_revision, :integer
      field :security_version, :integer
      field :authorization_version, :integer
    end
  end

  def list(user) do
    Repo.all(
      from g in Grant,
        join: c in Client,
        on: c.id == g.client_id,
        where: g.user_id == ^user.id and is_nil(g.revoked_at),
        select_merge: %{client_name: c.name},
        order_by: c.name
    )
  end

  def revoke(user, id) do
    with {:ok, id} <- Ecto.UUID.cast(id) do
      Repo.transact(fn ->
        Accounts.lock_user!(user.id)

        case revoke_matching(user.id, id) do
          {1, _} ->
            Audit.record("consent.revoked", user, %{target_type: "auth_grant", target_id: id})
            {:ok, id}

          _ ->
            {:error, :not_found}
        end
      end)
    else
      _ -> {:error, :not_found}
    end
  end

  def revoke_all(user) do
    Repo.transaction(fn ->
      Accounts.lock_user!(user.id)
      {count, _} = revoke_matching(user.id, nil)
      Audit.record("consent.revoked_all", user, %{target_type: "auth_user", target_id: user.id})
      count
    end)
  end

  defp revoke_matching(user_id, id) do
    q = from g in Grant, where: g.user_id == ^user_id and is_nil(g.revoked_at)
    q = if id, do: where(q, [g], g.id == ^id), else: q
    Repo.update_all(q, set: [revoked_at: DateTime.utc_now()], inc: [revision: 1])
  end

  def covers?(user, client, resource, scope) do
    case Repo.get_by(Grant,
           user_id: user.id,
           client_id: client.id,
           resource: resource_name(resource)
         ) do
      %Grant{revoked_at: nil, scopes: allowed} -> Enum.all?(String.split(scope), &(&1 in allowed))
      _ -> false
    end
  end

  # Serialize grants for a user through the same row lock used by account changes.
  def allow!(user, client, resource, scope) do
    user = Accounts.lock_user!(user.id)
    if !user.active, do: Repo.rollback(:inactive)
    keys = %{user_id: user.id, client_id: client.id, resource: resource_name(resource)}
    scopes = String.split(scope)

    grant =
      case Repo.get_by(Grant, Map.to_list(keys)) do
        nil ->
          Repo.insert!(struct!(Grant, Map.put(keys, :scopes, scopes)))

        g ->
          allowed = if g.revoked_at, do: scopes, else: Enum.uniq(g.scopes ++ scopes)
          Repo.update!(Ecto.Changeset.change(g, scopes: allowed, revoked_at: nil))
      end

    grant
  end

  def snapshot(id, grant, user) do
    Repo.insert(%Snapshot{
      token_id: id,
      grant_id: grant.id,
      grant_revision: grant.revision,
      security_version: user.security_version,
      authorization_version: user.authorization_version
    })
  end

  def inherit(id, %Snapshot{} = snapshot),
    do: Repo.insert(%Snapshot{snapshot | token_id: id, __meta__: %Snapshot{}.__meta__})

  def validate(id, client_id, sub, scope)
      when is_binary(id) and is_binary(sub) and is_binary(client_id) do
    q =
      from s in Snapshot,
        join: g in Grant,
        on: s.grant_id == g.id,
        join: u in User,
        on: g.user_id == u.id,
        where:
          s.token_id == ^id and g.client_id == ^client_id and u.id == ^sub and u.active and
            is_nil(g.revoked_at) and g.revision == s.grant_revision and
            u.security_version == s.security_version and
            u.authorization_version == s.authorization_version,
        select: {s, g}

    with {:ok, _} <- Ecto.UUID.cast(sub),
         {snapshot, grant} <- Repo.one(q),
         %Client{} = client <- OAuth.get_enabled_client(client_id),
         true <- allowed_now?(grant, client, scope) do
      {:ok, snapshot}
    else
      _ -> {:error, :invalid_grant}
    end
  end

  def validate(_, _, _, _), do: {:error, :invalid_grant}

  defp allowed_now?(grant, client, scope) do
    scopes = String.split(scope || "")
    client_scopes = Enum.map(client.authorized_scopes, & &1.name)

    Enum.all?(scopes, &(&1 in grant.scopes and &1 in client_scopes)) and
      case Resources.from_persisted(grant.resource) do
        {:ok, key} -> OAuth.client_allows_resource?(client, key)
        :error -> grant.resource == "identity"
      end
  end

  defp resource_name(nil), do: "identity"
  defp resource_name(resource), do: Resources.to_persisted(resource)
end
