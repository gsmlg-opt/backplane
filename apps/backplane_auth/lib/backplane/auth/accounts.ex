defmodule Backplane.Auth.Accounts do
  @moduledoc "Local users, password credentials, and browser sessions for Backplane Auth."

  import Ecto.Query

  alias Backplane.Auth.{Audit, RBAC}
  alias Backplane.Auth.Schemas.{PasswordCredential, Session, User}
  alias Backplane.Repo

  alias Backplane.Auth.Policy

  def create_user(attrs) when is_map(attrs) do
    %User{}
    |> User.changeset(attrs)
    |> Repo.insert()
  end

  def create_user_with_password(attrs, password, role_ids \\ []) when is_map(attrs) do
    changeset = %User{} |> managed_user_changeset(attrs) |> validate_password(password)

    Repo.transact(fn ->
      with {:ok, user} <- Repo.insert(changeset),
           :ok <- apply_roles(user, changeset, role_ids, nil),
           {:ok, _credential} <- store_password(user.id, password) do
        {:ok, user}
      end
    end)
  end

  def update_user(%User{} = previous, attrs, role_ids, previous_role_ids) when is_map(attrs) do
    Repo.transact(fn ->
      with {:ok, user} <- fetch_locked_user(previous.id),
           true <- user.email == previous.email and user.name == previous.name do
        changeset = managed_user_changeset(user, attrs)
        email_changed? = Ecto.Changeset.get_field(changeset, :email) != user.email

        changeset =
          if email_changed?,
            do: Ecto.Changeset.put_change(changeset, :email_verified_at, nil),
            else: changeset

        with {:ok, updated} <- Repo.update(changeset),
             :ok <- apply_roles(updated, changeset, role_ids, previous_role_ids) do
          {:ok, if(email_changed?, do: bump_security!(updated), else: updated)}
        end
      else
        false -> {:error, :stale_user}
        {:error, _} = error -> error
      end
    end)
  end

  defp managed_user_changeset(user, attrs) do
    user
    |> User.changeset(Map.take(attrs, [:email, :name, "email", "name"]))
    |> Ecto.Changeset.validate_required([:name])
  end

  defp apply_roles(user, changeset, role_ids, previous_role_ids) do
    case RBAC.replace_user_roles(user, role_ids, previous_role_ids) do
      :ok ->
        :ok

      {:error, :stale_roles} ->
        {:error,
         Ecto.Changeset.add_error(changeset, :role_ids, "have changed since this form opened")}

      {:error, _} ->
        {:error, Ecto.Changeset.add_error(changeset, :role_ids, "include an unavailable role")}
    end
  end

  def list_users do
    User
    |> order_by(:email)
    |> Repo.all()
  end

  def list_sessions do
    Session
    |> preload(:user)
    |> order_by(desc: :inserted_at)
    |> Repo.all()
  end

  def get_user(id) when is_binary(id), do: Repo.get(User, id)

  def set_password(%User{id: id}, password) do
    case validate_password(Ecto.Changeset.change(%PasswordCredential{}), password) do
      %{valid?: true} ->
        Repo.transact(fn ->
          with {:ok, user} <- fetch_locked_user(id),
               {:ok, credential} <- store_password(user.id, password) do
            bump_security!(user)
            {:ok, credential}
          end
        end)

      changeset ->
        {:error, changeset}
    end
  end

  @doc false
  def fetch_locked_user(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %User{} = user <- Repo.one(user_lock(id)) do
      {:ok, user}
    else
      _ -> {:error, :not_found}
    end
  end

  def lock_user!(id), do: Repo.one!(user_lock(id))

  defp user_lock(id), do: from(u in User, where: u.id == ^id, lock: "FOR UPDATE")

  def bump_security!(user) do
    revoke_sessions_for_user(user.id)
    user |> Ecto.Changeset.change(security_version: user.security_version + 1) |> Repo.update!()
  end

  defp validate_password(changeset, password) do
    if is_binary(password) and byte_size(password) <= 72 and
         String.valid?(password) and String.length(password) >= 8 do
      changeset
    else
      Ecto.Changeset.add_error(
        changeset,
        :password,
        "must contain at least 8 characters and at most 72 bytes"
      )
    end
  end

  defp store_password(user_id, password) do
    attrs = %{
      user_id: user_id,
      password_hash: Bcrypt.hash_pwd_salt(password),
      disabled_at: nil,
      password_changed_at: now()
    }

    case Repo.get_by(PasswordCredential, user_id: user_id) do
      nil ->
        %PasswordCredential{}
        |> PasswordCredential.changeset(attrs)
        |> Repo.insert()

      %PasswordCredential{} = credential ->
        credential
        |> PasswordCredential.changeset(attrs)
        |> Repo.update()
    end
  end

  def authenticate(email, password) when is_binary(email) and is_binary(password) do
    email = normalize_email(email)

    case get_user_by_email(email) do
      nil ->
        Bcrypt.no_user_verify()
        record_login_failure(nil, email, "invalid_credentials")
        {:error, :invalid_credentials}

      %User{active: false} = user ->
        record_login_failure(user, email, "inactive")
        {:error, :inactive}

      %User{password_credential: nil} = user ->
        Bcrypt.no_user_verify()
        record_login_failure(user, email, "invalid_credentials")
        {:error, :invalid_credentials}

      %User{password_credential: %PasswordCredential{disabled_at: disabled}} = user
      when not is_nil(disabled) ->
        Bcrypt.no_user_verify()
        record_login_failure(user, email, "invalid_credentials")
        {:error, :invalid_credentials}

      %User{password_credential: credential} = user ->
        if byte_size(password) <= 72 and Bcrypt.verify_pass(password, credential.password_hash) do
          Audit.record("login.primary_verified", user, target_attrs(user))
          {:ok, user}
        else
          record_login_failure(user, email, "invalid_credentials")
          {:error, :invalid_credentials}
        end
    end
  end

  def disable_user(%User{} = user, actor \\ nil) do
    result =
      Repo.transact(fn ->
        user = lock_user!(user.id)

        with {:ok, disabled} <- user |> User.changeset(%{active: false}) |> Repo.update() do
          {:ok, bump_security!(disabled)}
        end
      end)

    with {:ok, disabled} <- result do
      revoke_sessions_for_user(disabled.id)
      Audit.record("user.disabled", actor || disabled, target_attrs(disabled))
      {:ok, disabled}
    end
  end

  def create_session(%User{id: user_id}, attrs \\ %{}) when is_map(attrs) do
    token = random_token()
    user = get_user(user_id)

    attrs = %{
      user_id: user_id,
      token_hash: token_hash(token),
      security_version: user.security_version,
      primary_authenticated_at: attr(attrs, :primary_authenticated_at),
      authenticated_at: attr(attrs, :authenticated_at, now()),
      amr: attr(attrs, :amr, []),
      last_seen_at: now(),
      mfa_verified_at: attr(attrs, :mfa_verified_at),
      user_agent: attr(attrs, :user_agent),
      ip: attr(attrs, :ip),
      expires_at:
        attr(attrs, :expires_at, DateTime.add(now(), Policy.seconds(:session), :second)),
      metadata: attr(attrs, :metadata, %{})
    }

    case %Session{} |> Session.changeset(attrs) |> Repo.insert() do
      {:ok, session} ->
        Audit.record(
          "session.created",
          user,
          Map.merge(target_attrs(user), %{metadata: %{"session_id" => session.id}})
        )

        {:ok, %{session: session, token: token}}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  def get_session_by_token(token) when is_binary(token) do
    hashed = token_hash(token)
    now = now()
    idle_since = DateTime.add(now, -Policy.seconds(:idle))

    Session
    |> join(:inner, [s], u in User,
      on: s.user_id == u.id and u.active and s.security_version == u.security_version
    )
    |> where([s], s.last_seen_at > ^idle_since)
    |> where([session], session.token_hash == ^hashed)
    |> where([session], is_nil(session.revoked_at))
    |> where([session], session.expires_at > ^now)
    |> Repo.one()
    |> case do
      %Session{} = session ->
        if DateTime.diff(now, session.last_seen_at) >= min(300, div(Policy.seconds(:idle), 2)) do
          Repo.update_all(
            from(s in Session,
              where: s.id == ^session.id and s.last_seen_at == ^session.last_seen_at
            ),
            set: [last_seen_at: now]
          )
        end

        {:ok, session}

      nil ->
        {:error, :not_found}
    end
  end

  def revoke_session(%Session{} = session, actor \\ nil) do
    result =
      session
      |> Session.changeset(%{revoked_at: now()})
      |> Repo.update()

    with {:ok, revoked} <- result do
      Audit.record(
        "session.revoked",
        actor || %{actor_type: "auth_session", actor_id: revoked.id},
        %{target_type: "auth_session", target_id: revoked.id}
      )

      {:ok, revoked}
    end
  end

  def revoke_session_by_id(id, actor \\ nil) when is_binary(id) do
    case Repo.get(Session, id) do
      %Session{} = session -> revoke_session(session, actor)
      nil -> {:error, :not_found}
    end
  end

  def update_profile(%User{} = user, attrs) do
    user |> User.changeset(Map.take(attrs, [:name])) |> Repo.update()
  end

  def list_sessions(%User{id: id, security_version: version}) do
    Repo.all(
      from s in Session,
        where:
          s.user_id == ^id and s.security_version == ^version and is_nil(s.revoked_at) and
            s.expires_at > ^now() and
            s.last_seen_at > ^DateTime.add(now(), -Policy.seconds(:idle)),
        order_by: [desc: s.inserted_at]
    )
  end

  def revoke_owned_session(%User{} = user, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Session{} = session <- Repo.get_by(Session, id: id, user_id: user.id) do
      revoke_session(session, user)
    else
      _ -> {:error, :not_found}
    end
  end

  def revoke_other_sessions(%User{id: id} = user, current_id) do
    q = from s in Session, where: s.user_id == ^id and is_nil(s.revoked_at)

    {count, _} =
      Repo.update_all(if(is_nil(current_id), do: q, else: where(q, [s], s.id != ^current_id)),
        set: [revoked_at: now()]
      )

    Audit.record("session.revoked_many", user, target_attrs(user))
    {:ok, count}
  end

  defp get_user_by_email(email) do
    User
    |> where(email: ^normalize_email(email))
    |> preload(:password_credential)
    |> Repo.one()
  end

  def mark_login(%User{} = user) do
    user
    |> User.changeset(%{last_login_at: now()})
    |> Repo.update()
  end

  defp record_login_failure(user, email, reason) do
    Audit.record("login.failure", user, %{
      target_type: if(user, do: "auth_user", else: nil),
      target_id: user && user.id,
      severity: "warning",
      metadata: %{"email" => email, "reason" => reason}
    })
  end

  defp target_attrs(%User{id: id}) do
    %{target_type: "auth_user", target_id: id}
  end

  defp revoke_sessions_for_user(user_id) do
    Session
    |> where([session], session.user_id == ^user_id)
    |> where([session], is_nil(session.revoked_at))
    |> Repo.update_all(set: [revoked_at: now(), updated_at: now()])
  end

  defp attr(attrs, key, default \\ nil) do
    Map.get(attrs, key, Map.get(attrs, to_string(key), default))
  end

  defp normalize_email(email) when is_binary(email),
    do: email |> String.trim() |> String.downcase()

  defp now, do: DateTime.utc_now()

  defp random_token do
    32
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  defp token_hash(token) do
    :sha256
    |> :crypto.hash(token)
    |> Base.encode16(case: :lower)
  end
end
