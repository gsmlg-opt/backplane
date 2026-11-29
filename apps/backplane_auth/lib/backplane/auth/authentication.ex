defmodule Backplane.Auth.Authentication do
  @moduledoc "Completes browser-bound authentication after all required factors succeed."
  alias Backplane.Auth.{Accounts, Audit, MFA, Policy, Transactions}
  alias Backplane.Auth.Schemas.{AuthorizationTransaction, LoginTransaction, Session}
  alias Backplane.Repo

  @account_paths ~w(/account /account/profile /account/security /account/identities /account/sessions /account/applications)

  def start_login(binding, nil),
    do: Transactions.new(LoginTransaction, binding, %{stage: "pending"})

  def start_login(binding, authorization) do
    with {:ok, %{session_id: nil} = auth} <-
           Transactions.lookup(AuthorizationTransaction, authorization, binding) do
      Transactions.new(LoginTransaction, binding, %{stage: "pending", authorization_id: auth.id})
    else
      _ -> {:error, :invalid_transaction}
    end
  end

  def start_reauth(binding, %Session{} = session, path) when path in @account_paths do
    Transactions.new(LoginTransaction, binding, %{
      stage: "pending",
      session_id: session.id,
      user_id: session.user_id,
      return_to: path
    })
  end

  def start_reauth(_, _, _), do: {:error, :invalid_transaction}

  def password(token, binding, email, password, attrs)
      when is_binary(email) and is_binary(password) do
    transact(token, binding, "pending", fn tx ->
      with :ok <- Backplane.Auth.RateLimit.login(email, attrs[:ip]),
           :ok <- original_session(tx, attrs),
           {:ok, user} <- Accounts.authenticate(email, password),
           true <- is_nil(tx.user_id) or tx.user_id == user.id do
        primary(tx, user, "pwd", attrs)
      else
        {:error, :rate_limited} -> {:error, :rate_limited}
        _ -> failed(tx, :invalid_credentials)
      end
    end)
  end

  def password(_, _, _, _, _), do: {:error, :invalid_credentials}

  def federated(token, binding, verified, method, attrs)
      when method in ["github", "google", "apple"] do
    transact(token, binding, "pending", fn tx ->
      with :ok <- original_session(tx, attrs),
           true <- is_nil(tx.user_id) or tx.user_id == verified.id,
           true <- is_nil(tx.session_id) or MFA.enabled?(verified.id) do
        primary(tx, verified, method, attrs)
      else
        _ -> failed(tx, :reauthenticate)
      end
    end)
  end

  defp primary(tx, verified, method, attrs) do
    user = Accounts.lock_user!(verified.id)

    if !user.active or user.security_version != verified.security_version,
      do: Repo.rollback(:invalid_transaction)

    if method != "pwd" do
      Audit.record("login.primary_verified", user, %{metadata: %{method: method}})
    end

    tx =
      Ecto.Changeset.change(tx,
        user_id: user.id,
        primary_method: method,
        primary_authenticated_at: DateTime.utc_now(),
        security_version: user.security_version
      )
      |> Repo.update!()

    if MFA.enabled?(user.id) do
      await_factor(tx)
    else
      complete(tx, user, attrs, nil)
    end
  end

  defp await_factor(tx) do
    handle = Transactions.random()
    expiry = DateTime.add(DateTime.utc_now(), Policy.seconds(:mfa_challenge))
    expiry = if DateTime.before?(expiry, tx.expires_at), do: expiry, else: tx.expires_at

    Repo.update!(
      Ecto.Changeset.change(tx,
        stage: "mfa",
        digest: Transactions.digest(handle),
        expires_at: expiry,
        attempts: 0
      )
    )

    Audit.record("mfa.challenge", %{actor_type: "auth_user", actor_id: tx.user_id}, %{
      target_id: tx.id,
      target_type: "auth_transaction"
    })

    {:mfa_required, handle}
  end

  def mfa_pending?(token, binding),
    do: match?({:ok, %{stage: "mfa"}}, Transactions.lookup(LoginTransaction, token, binding))

  def mfa(token, binding, code, attrs) do
    transact(token, binding, "mfa", fn tx ->
      user = Accounts.lock_user!(tx.user_id)

      with :ok <- Backplane.Auth.RateLimit.take("mfa", user.id, 10),
           true <- user.active and user.security_version == tx.security_version,
           :ok <- original_session(tx, attrs),
           {:ok, method} <- MFA.verify(user, code) do
        complete(tx, user, attrs, method)
      else
        _ ->
          Audit.record("mfa.failure", user)
          failed(tx, :invalid_code)
      end
    end)
  end

  defp transact(token, binding, stage, fun) do
    Repo.transaction(fn ->
      case Transactions.lookup(LoginTransaction, token, binding, true) do
        {:ok, %{stage: ^stage, attempts: n} = tx} when n < 5 -> fun.(tx)
        _ -> Repo.rollback(:invalid_transaction)
      end
    end)
    |> case do
      {:ok, result} -> result
      error -> error
    end
  end

  defp failed(tx, error) do
    Repo.update!(Ecto.Changeset.change(tx, attempts: tx.attempts + 1))
    {:error, error}
  end

  defp original_session(%{session_id: nil}, _), do: :ok

  defp original_session(%{session_id: id}, %{previous_token: token}) when is_binary(token) do
    case Accounts.get_session_by_token(token) do
      {:ok, %{id: ^id}} -> :ok
      _ -> {:error, :invalid_transaction}
    end
  end

  defp original_session(_, _), do: {:error, :invalid_transaction}

  defp complete(tx, user, attrs, mfa_method) do
    now = DateTime.utc_now()

    attrs =
      Map.merge(attrs, %{
        primary_authenticated_at: tx.primary_authenticated_at,
        authenticated_at: now,
        amr: Enum.reject([tx.primary_method, mfa_method], &is_nil/1),
        mfa_verified_at: if(mfa_method, do: now)
      })

    if is_binary(attrs[:previous_token]) do
      with {:ok, existing} <- Accounts.get_session_by_token(attrs.previous_token),
           do: Accounts.revoke_session(existing)
    end

    if mfa_method, do: Audit.record("mfa.completed", user, %{metadata: %{method: mfa_method}})
    {:ok, %{session: session, token: token}} = Accounts.create_session(user, attrs)
    {:ok, _} = Accounts.mark_login(user)
    Audit.record("login.success", user, %{target_type: "auth_session", target_id: session.id})

    authorization =
      if tx.authorization_id, do: Transactions.connect(tx.authorization_id, user, session)

    Repo.delete!(tx)

    {:ok,
     %{
       token: token,
       session: session,
       user: user,
       authorization: authorization,
       return_to: tx.return_to
     }}
  end

  def recent?(%Session{authenticated_at: %DateTime{} = at}),
    do: Policy.recent?(at)

  def recent?(_), do: false

  def recent_for?(user, %Session{id: id}) do
    case Repo.get(Session, id) do
      %Session{} = session ->
        user.active and session.user_id == user.id and is_nil(session.revoked_at) and
          session.security_version == user.security_version and
          DateTime.after?(session.expires_at, DateTime.utc_now()) and
          DateTime.diff(DateTime.utc_now(), session.last_seen_at) < Policy.seconds(:idle) and
          recent?(session) and
          (!MFA.enabled?(user.id) or not is_nil(session.mfa_verified_at))

      _ ->
        false
    end
  end

  def recent_for?(_, _), do: false
end
