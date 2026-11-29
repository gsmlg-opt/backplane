defmodule Backplane.Auth.Identities do
  @moduledoc "Canonical identity ownership and sign-in method management."

  import Ecto.Query

  alias Backplane.Accounts.{AuthProvider, ProviderCredentials}
  alias Backplane.Auth.Schemas.{Identity, PasswordCredential, User}
  alias Backplane.Repo

  def get_by_subject(issuer, subject) when is_binary(issuer) and is_binary(subject) do
    Identity
    |> where(issuer: ^issuer, subject: ^subject)
    |> preload([:user, :provider])
    |> Repo.one()
  end

  def list(%User{id: user_id}) do
    Identity
    |> where(user_id: ^user_id)
    |> order_by([identity], asc: identity.inserted_at, asc: identity.id)
    |> preload(:provider)
    |> Repo.all()
  end

  @doc "Binds claims from a verified provider exchange to the authenticated owner."
  def link(%User{id: user_id}, %AuthProvider{} = provider, attrs) when is_map(attrs) do
    Repo.transact(fn ->
      with %User{active: true} <- lock_user(user_id),
           %AuthProvider{enabled: true, updated_at: revision} <-
             Repo.one(
               from provider in AuthProvider,
                 where: provider.id == ^provider.id,
                 lock: "FOR SHARE"
             ),
           true <- revision == provider.updated_at do
        attrs =
          attrs
          |> Map.take([:issuer, :subject, :email, :name, :verification_source])
          |> Map.merge(%{user_id: user_id, provider_id: provider.id, seen_at: DateTime.utc_now()})

        %Identity{} |> Identity.changeset(attrs) |> Repo.insert(mode: :savepoint)
      else
        _ -> {:error, :account_or_provider_unavailable}
      end
    end)
  end

  def unlink(%User{id: user_id}, identity_id) when is_binary(identity_id) do
    Repo.transact(fn ->
      with {:ok, identity_id} <- Ecto.UUID.cast(identity_id),
           %User{active: true} = user <- lock_user(user_id),
           %Identity{} = identity <- Repo.get_by(Identity, id: identity_id, user_id: user_id) do
        if other_sign_in_method?(identity, user) do
          Repo.delete(identity)
        else
          {:error, :last_sign_in_method}
        end
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp lock_user(id) do
    Repo.one(from user in User, where: user.id == ^id, lock: "FOR UPDATE")
  end

  defp other_sign_in_method?(%Identity{id: id}, %User{id: user_id, email: email}) do
    Repo.exists?(
      from password in PasswordCredential,
        where: password.user_id == ^user_id and is_nil(password.disabled_at)
    ) or
      usable_provider?(user_id, email, id)
  end

  defp usable_provider?(user_id, email, excluded_identity_id) do
    from(identity in Identity,
      join: provider in assoc(identity, :provider),
      where:
        identity.user_id == ^user_id and identity.id != ^excluded_identity_id and provider.enabled,
      select: {provider, identity.issuer, identity.email}
    )
    |> Repo.all(log: false)
    |> Enum.any?(fn {provider, issuer, identity_email} ->
      ProviderCredentials.usable_identity?(provider, issuer, identity_email || email)
    end)
  end
end
