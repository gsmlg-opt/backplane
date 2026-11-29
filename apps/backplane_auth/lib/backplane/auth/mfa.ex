defmodule Backplane.Auth.MFA do
  @moduledoc "TOTP enrollment, single-use time steps and recovery codes, serialized on the account row."
  import Bitwise
  import Ecto.Query
  alias Backplane.Auth.{Accounts, Audit, Policy, RateLimit, Transactions}
  alias Backplane.Auth.Schemas.User
  alias Backplane.Repo
  alias Backplane.Settings.Encryption

  defmodule Factor do
    @moduledoc false
    use Ecto.Schema
    @primary_key {:user_id, :binary_id, autogenerate: false}
    schema "auth_totp_factors" do
      field :enrollment_id, :binary_id
      field :secret, :binary, redact: true
      field :confirmed_at, :utc_datetime_usec
      field :last_step, :integer
      field :expires_at, :utc_datetime_usec
    end
  end

  defmodule RecoveryCode do
    @moduledoc false
    use Ecto.Schema
    @primary_key false
    schema "auth_recovery_codes" do
      field :user_id, :binary_id
      field :digest, :binary, redact: true
      field :used_at, :utc_datetime_usec
    end
  end

  def enabled?(user_id),
    do:
      Repo.exists?(from f in Factor, where: f.user_id == ^user_id and not is_nil(f.confirmed_at))

  def enabled_user_ids(user_ids) do
    from(f in Factor,
      where: f.user_id in ^user_ids and not is_nil(f.confirmed_at),
      select: f.user_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  def enroll(user, session) do
    secured_change(user, session, fn user ->
      case begin_locked(user, session.id) do
        {:ok, secret} -> secret
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  def pending(user, session) do
    secured_change(user, session, fn user ->
      case pending_secret(user, session.id) do
        {:ok, secret} -> secret
        _ -> Repo.rollback(:not_found)
      end
    end)
  end

  @doc "Starts an authenticator enrollment for an active account on the trusted admin surface."
  def start_admin_enrollment(%User{} = user) do
    admin_change(user, fn current ->
      id = Ecto.UUID.generate()

      with {:ok, secret} <- begin_locked(current, id) do
        {:ok, %{id: id, secret: secret}}
      end
    end)
  end

  @doc "Confirms a trusted admin enrollment and returns the new recovery codes once."
  def confirm_admin_enrollment(%User{} = user, id, code) do
    with {:ok, user_id} <- Ecto.UUID.cast(user.id),
         :ok <- RateLimit.take("enrollment", user_id, 10) do
      admin_change(user, fn current ->
        actor = %{actor_type: "admin_ui", actor_id: "backplane_admin"}
        target = %{target_type: "auth_user", target_id: current.id}

        with {:ok, codes} <- confirm_locked(current, id, code),
             {:ok, _event} <- Audit.record("mfa.enrolled", actor, target) do
          {:ok, codes}
        end
      end)
    else
      :error -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc "Cancels a live enrollment identified by the trusted admin setup handle."
  def cancel_admin_enrollment(%User{} = user, id) do
    admin_change(user, fn current ->
      with {:ok, factor} <- owned_pending_factor(current, id),
           {:ok, _factor} <- Repo.delete(factor) do
        {:ok, :ok}
      end
    end)
  end

  defp admin_change(user, fun) do
    Repo.transact(fn ->
      case Accounts.fetch_locked_user(user.id) do
        {:ok, %User{active: true} = current} -> fun.(current)
        {:ok, %User{}} -> {:error, :inactive}
        {:error, _reason} = error -> error
      end
    end)
  end

  defp begin_locked(user, owner) do
    with :ok <- allow_enrollment(Repo.get(Factor, user.id), owner) do
      secret = :crypto.strong_rand_bytes(20)

      factor = %Factor{
        user_id: user.id,
        enrollment_id: owner,
        secret: Encryption.encrypt(secret),
        expires_at: DateTime.add(DateTime.utc_now(), Policy.seconds(:enrollment))
      }

      Repo.insert!(factor,
        on_conflict: {:replace, [:secret, :expires_at, :enrollment_id]},
        conflict_target: :user_id
      )

      {:ok, Base.encode32(secret, padding: false)}
    end
  end

  defp allow_enrollment(%Factor{confirmed_at: confirmed}, _owner)
       when not is_nil(confirmed),
       do: {:error, :already_enrolled}

  defp allow_enrollment(
         %Factor{enrollment_id: existing, expires_at: %DateTime{} = expires},
         owner
       )
       when existing != owner do
    if DateTime.after?(expires, DateTime.utc_now()),
      do: {:error, :enrollment_in_progress},
      else: :ok
  end

  defp allow_enrollment(_factor, _owner), do: :ok

  defp owned_pending_factor(user, owner) do
    with true <- is_binary(owner),
         %Factor{confirmed_at: nil, enrollment_id: ^owner, expires_at: %DateTime{} = expires} =
           factor <- Repo.get(Factor, user.id),
         true <- DateTime.after?(expires, DateTime.utc_now()) do
      {:ok, factor}
    else
      _ -> {:error, :invalid_enrollment}
    end
  end

  defp pending_secret(user, owner) do
    with {:ok, factor} <- owned_pending_factor(user, owner),
         {:ok, secret} <- Encryption.decrypt(factor.secret),
         do: {:ok, Base.encode32(secret, padding: false)}
  end

  def confirm(user, session, code) do
    with :ok <- RateLimit.take("enrollment", user.id, 10) do
      secured_change(user, session, fn user ->
        case confirm_locked(user, session.id, code) do
          {:ok, codes} ->
            Audit.record("mfa.enrolled", user)
            codes

          _ ->
            Repo.rollback(:invalid_code)
        end
      end)
    end
  end

  defp confirm_locked(user, owner, code) do
    with {:ok, factor} <- owned_pending_factor(user, owner),
         {:ok, step} <- matched_step(factor, code) do
      Repo.update!(
        Ecto.Changeset.change(factor,
          confirmed_at: DateTime.utc_now(),
          expires_at: nil,
          last_step: step,
          enrollment_id: nil
        )
      )

      codes = replace_codes(user)
      Accounts.bump_security!(user)
      {:ok, codes}
    else
      {:error, :invalid_enrollment} = error -> error
      _ -> {:error, :invalid_code}
    end
  end

  defp cancel_pending(user_id, owner) do
    Repo.delete_all(
      from f in Factor,
        where: f.user_id == ^user_id and f.enrollment_id == ^owner and is_nil(f.confirmed_at)
    )
  end

  def cancel(user, session) do
    secured_change(user, session, fn user ->
      cancel_pending(user.id, session.id)
      :ok
    end)
  end

  def disable(user, session) do
    secured_change(user, session, fn user ->
      case Repo.delete_all(
             from f in Factor, where: f.user_id == ^user.id and not is_nil(f.confirmed_at)
           ) do
        {0, _} -> Repo.rollback(:not_enrolled)
        {1, _} -> :ok
      end

      Accounts.bump_security!(user)
      Audit.record("mfa.disabled", user)
      :ok
    end)
  end

  def regenerate(user, session) do
    secured_change(user, session, fn user ->
      if !enabled?(user.id), do: Repo.rollback(:not_enrolled)
      Audit.record("mfa.recovery_regenerated", user)
      replace_codes(user)
    end)
  end

  # Caller owns the user lock and the surrounding authentication transaction.
  def verify(user, code) when is_binary(code) and byte_size(code) <= 64 do
    with %Factor{confirmed_at: confirmed} = f when not is_nil(confirmed) <-
           Repo.get(Factor, user.id) do
      if Regex.match?(~r/\A[0-9]{6}\z/, code) do
        with {:ok, step} <- matched_step(f, code),
             true <- step > f.last_step do
          Repo.update!(Ecto.Changeset.change(f, last_step: step))
          {:ok, "otp"}
        else
          _ -> {:error, :invalid_code}
        end
      else
        q =
          from r in RecoveryCode,
            where:
              r.user_id == ^user.id and r.digest == ^Transactions.digest(code) and
                is_nil(r.used_at)

        first_use =
          not Repo.exists?(
            from r in RecoveryCode, where: r.user_id == ^user.id and not is_nil(r.used_at)
          )

        case Repo.update_all(q, set: [used_at: DateTime.utc_now()]) do
          {1, _} ->
            Audit.record("mfa.recovery_used", user)
            if first_use, do: Backplane.Auth.Notifications.recovery_used(user)
            {:ok, "recovery_code"}

          _ ->
            {:error, :invalid_code}
        end
      end
    else
      _ -> {:error, :invalid_code}
    end
  end

  def verify(_, _), do: {:error, :invalid_code}

  defp matched_step(f, code) when is_binary(code) do
    with {:ok, secret} <- Encryption.decrypt(f.secret) do
      step = div(System.system_time(:second), 30)

      case Enum.find(
             [step, step - 1, step + 1],
             &Plug.Crypto.secure_compare(totp(secret, &1), code)
           ) do
        nil -> {:error, :invalid_code}
        match -> {:ok, match}
      end
    end
  end

  defp matched_step(_, _), do: {:error, :invalid_code}

  @doc false
  def totp(secret, step) do
    mac = :crypto.mac(:hmac, :sha, secret, <<step::unsigned-big-64>>)
    offset = band(:binary.last(mac), 15)
    <<_::binary-size(offset), _::1, number::31, _::binary>> = mac
    number |> rem(1_000_000) |> Integer.to_string() |> String.pad_leading(6, "0")
  end

  defp secured_change(user, session, fun) do
    Repo.transaction(fn ->
      user = Accounts.lock_user!(user.id)

      if !Backplane.Auth.Authentication.recent_for?(user, session),
        do: Repo.rollback(:reauthenticate)

      fun.(user)
    end)
  end

  defp replace_codes(user) do
    Repo.delete_all(from r in RecoveryCode, where: r.user_id == ^user.id)
    codes = for _ <- 1..10, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

    Repo.insert_all(
      RecoveryCode,
      Enum.map(codes, &%{user_id: user.id, digest: Transactions.digest(&1)})
    )

    codes
  end
end
