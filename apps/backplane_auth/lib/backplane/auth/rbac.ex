defmodule Backplane.Auth.RBAC do
  @moduledoc "Role assignments and registered OAuth scopes for Backplane Auth users."

  import Ecto.Query

  alias Backplane.Auth.{Accounts, OAuth}
  alias Backplane.Auth.Schemas.{Role, RoleScope, User, UserRole}
  alias Backplane.Repo

  @system_roles [
    %{name: "admin", label: "Admin", system: true},
    %{name: "member", label: "Member", system: true},
    %{name: "viewer", label: "Viewer", system: true}
  ]

  def create_role(attrs) when is_map(attrs) do
    %Role{}
    |> Role.changeset(attrs)
    |> Repo.insert()
  end

  def get_role(name) when is_binary(name) do
    Repo.get_by(Role, name: name |> String.trim() |> String.downcase())
  end

  def list_roles do
    Role
    |> preload(:role_scopes)
    |> order_by(:name)
    |> Repo.all()
  end

  def delete_role(%Role{system: true}), do: {:error, :system_role}
  def delete_role(%Role{} = role), do: Repo.delete(role)

  def assign_role_scope(%Role{id: role_id}, scope_name) when is_binary(scope_name) do
    scope_name = String.trim(scope_name)

    case OAuth.get_scope(scope_name) do
      nil ->
        {:error, :unknown_scope}

      _scope ->
        case Repo.get_by(RoleScope, role_id: role_id, scope_name: scope_name) do
          %RoleScope{} = role_scope ->
            {:ok, role_scope}

          nil ->
            %RoleScope{}
            |> RoleScope.changeset(%{role_id: role_id, scope_name: scope_name})
            |> Repo.insert()
        end
    end
  end

  def assign_user_role(%User{id: user_id}, %Role{id: role_id}) do
    Repo.transact(fn ->
      with {:ok, _user} <- Accounts.fetch_locked_user(user_id),
           {:ok, default} <- default_role_id(),
           {:ok, assignment} <- find_or_assign_role(user_id, role_id, default) do
        if role_id != default do
          user_roles_query(user_id) |> where(role_id: ^default) |> Repo.delete_all()
        end

        {:ok, assignment}
      end
    end)
  end

  def revoke_user_role(%User{id: user_id}, %Role{id: role_id}) do
    Repo.transact(fn ->
      with {:ok, _user} <- Accounts.fetch_locked_user(user_id),
           {:ok, default} <- default_role_id(),
           %UserRole{} = assignment <- Repo.get_by(UserRole, user_id: user_id, role_id: role_id),
           :ok <- ensure_removable_role(user_id, role_id, default) do
        delete_user_role(assignment)
      else
        nil -> {:error, :not_found}
        {:error, _} = error -> error
      end
    end)
  end

  defp find_or_assign_role(user_id, role_id, default) do
    case Repo.get_by(UserRole, user_id: user_id, role_id: role_id) do
      %UserRole{} = assignment ->
        {:ok, assignment}

      nil ->
        if role_id == default and Repo.exists?(user_roles_query(user_id)) do
          {:error, :default_role}
        else
          insert_user_role(user_id, role_id)
        end
    end
  end

  defp ensure_removable_role(user_id, default, default) do
    if Repo.exists?(user_roles_query(user_id) |> where([a], a.role_id != ^default)),
      do: :ok,
      else: {:error, :default_role}
  end

  defp ensure_removable_role(_user_id, _role_id, _default), do: :ok

  # The account transaction owns the user lock and rolls back failed replacements.
  @doc false
  def replace_user_roles(%User{id: user_id}, selected, previous_ids) do
    with {:ok, selected} <- cast_role_ids(selected),
         {:ok, desired} <- managed_role_ids(selected),
         :ok <- validate_role_ids(desired) do
      current = Repo.all(user_roles_query(user_id))
      current_ids = MapSet.new(current, & &1.role_id)

      if is_nil(previous_ids) or current_ids == MapSet.new(previous_ids) do
        removed = Enum.reject(current, &MapSet.member?(desired, &1.role_id))
        added = MapSet.difference(desired, current_ids)

        with :ok <- write_role_changes(added, &insert_user_role(user_id, &1)) do
          write_role_changes(removed, &delete_user_role/1)
        end
      else
        {:error, :stale_roles}
      end
    end
  end

  defp cast_role_ids(ids) when is_list(ids) do
    Enum.reduce_while(ids, {:ok, MapSet.new()}, fn id, {:ok, roles} ->
      case Ecto.UUID.cast(id) do
        {:ok, uuid} -> {:cont, {:ok, MapSet.put(roles, uuid)}}
        :error -> {:halt, {:error, :invalid_roles}}
      end
    end)
  end

  defp cast_role_ids(_ids), do: {:error, :invalid_roles}

  defp managed_role_ids(selected) do
    with {:ok, default} <- default_role_id() do
      custom = MapSet.delete(selected, default)
      {:ok, if(MapSet.size(custom) == 0, do: MapSet.new([default]), else: custom)}
    end
  end

  defp default_role_id do
    case get_role("default_user") do
      %Role{id: id} -> {:ok, id}
      nil -> {:error, :invalid_roles}
    end
  end

  defp user_roles_query(user_id), do: from(a in UserRole, where: a.user_id == ^user_id)

  defp validate_role_ids(selected) do
    ids = MapSet.to_list(selected)
    existing = Repo.all(from role in Role, where: role.id in ^ids, select: role.id)
    if MapSet.new(existing) == selected, do: :ok, else: {:error, :invalid_roles}
  end

  defp write_role_changes(changes, operation) do
    Enum.reduce_while(changes, :ok, fn change, :ok ->
      case operation.(change) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp insert_user_role(user_id, role_id) do
    %UserRole{}
    |> UserRole.changeset(%{user_id: user_id, role_id: role_id})
    |> Repo.insert()
  end

  defp delete_user_role(assignment), do: Repo.delete(assignment, stale_error_field: :role_id)

  @doc """
  Validates that each requested scope is available to active users.

  Client and resource policies independently restrict authorization.
  """
  def validate_user_scopes(%User{} = user, scope) do
    requested = scope |> to_string() |> String.split(" ", trim: true)
    effective = effective_scope_names(user)

    if user.active and Enum.all?(requested, &(&1 in effective)) do
      :ok
    else
      {:error, :invalid_scope}
    end
  end

  def effective_scope_names(%User{active: false}), do: []

  def effective_scope_names(%User{active: true}) do
    OAuth.list_scopes()
    |> Enum.map(& &1.name)
    |> Enum.concat(~w(openid email profile))
    |> Enum.uniq()
    |> Enum.sort()
  end

  def list_user_roles do
    UserRole
    |> join(:inner, [user_role], user in assoc(user_role, :user))
    |> join(:inner, [user_role, _user], role in assoc(user_role, :role))
    |> order_by([_user_role, user, role], asc: user.email, asc: role.name)
    |> preload([_user_role, user, role], user: user, role: {role, :role_scopes})
    |> Repo.all()
  end

  def seed_system_roles do
    Enum.each(@system_roles, fn attrs ->
      case get_role(attrs.name) do
        nil -> create_role(attrs)
        %Role{} -> :ok
      end
    end)

    :ok
  end
end
