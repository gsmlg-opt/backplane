defmodule Backplane.Auth.Lifecycle do
  @moduledoc "Admission, verified addresses and one-time account actions."
  import Ecto.Query

  alias Backplane.Auth.{
    Accounts,
    Audit,
    Authentication,
    Notifications,
    Policy,
    RateLimit,
    Transactions
  }

  alias Backplane.Auth.Schemas.User
  alias Backplane.Repo
  alias Backplane.Settings

  defmodule Challenge do
    @moduledoc false
    use Ecto.Schema
    @primary_key {:id, :binary_id, autogenerate: true}
    schema "auth_challenges" do
      field :user_id, :binary_id
      field :purpose, :string
      field :subject, :string
      field :email, :string
      field :security_version, :integer
      field :digest, :binary, redact: true
      field :expires_at, :utc_datetime_usec
      field :used_at, :utc_datetime_usec
      field :sent_at, :utc_datetime_usec
      field :encrypted_message, :binary, redact: true
    end
  end

  def registration_open? do
    # Admission changes must reach every node on the next account creation.
    match?(%{value: %{"v" => true}}, Repo.get(Settings.Setting, "auth.registration.open"))
  end

  def register(email, name, password) do
    Repo.transact(fn ->
      with true <- registration_open?(),
           true <- Notifications.available?(),
           {:ok, user} <- Accounts.create_user(%{email: email, name: name}),
           {:ok, _} <- Accounts.set_password(user, password),
           {:ok, _} <- resend(Accounts.get_user(user.id)) do
        {:ok, user}
      else
        false -> {:error, :registration_unavailable}
        error -> error
      end
    end)
  end

  def invite(email), do: issue("invite", normalize(email), nil)
  def resend(user), do: issue("verify", user.email, user)

  def forgot(email) do
    email = normalize(email)

    cond do
      !Notifications.available?() ->
        {:error, :mail_unavailable}

      RateLimit.take("forgot", email, 3) != :ok ->
        :ok

      true ->
        with %User{active: true, email_verified_at: %DateTime{}} = user <-
               Repo.get_by(User, email: email),
             do: issue("reset", email, user)

        :ok
    end
  end

  def accept_invitation(token, name, password) do
    consume("invite", token, fn c ->
      with {:ok, user} <- create_verified(c.email, name),
           {:ok, _} <- Accounts.set_password(user, password),
           do: {:ok, user}
    end)
  end

  def admit_external(email, name, invite) do
    email = normalize(email)

    if registration_open?() do
      create_verified(email, name)
    else
      consume("invite", invite, fn c ->
        if c.email == email,
          do: create_verified(email, name),
          else: {:error, :invitation_required}
      end)
    end
  end

  def start_external_email(email, handle) do
    issue("external_email", normalize(email), nil, handle)
  end

  def external_email(token, handle) do
    consume("external_email", token, fn c ->
      if c.subject == subject(handle), do: {:ok, c.email}, else: {:error, :invalid_challenge}
    end)
  end

  def change_email(user, session, email) do
    Repo.transact(fn ->
      current = Accounts.lock_user!(user.id)

      if Authentication.recent_for?(current, session),
        do: issue("verify", normalize(email), current),
        else: {:error, :reauthenticate}
    end)
  end

  def change_password(user, session, password) do
    Repo.transact(fn ->
      current = Accounts.lock_user!(user.id) |> Repo.preload(:password_credential)

      with true <- Authentication.recent_for?(current, session),
           true <-
             not is_nil(current.password_credential) or not is_nil(current.email_verified_at) or
               {:error, :verification_required},
           {:ok, _} <- Accounts.set_password(current, password) do
        Audit.record("password.changed", current)
        {:ok, :sign_in_required}
      else
        false -> {:error, :reauthenticate}
        error -> error
      end
    end)
  end

  def verify_email(token) do
    consume("verify", token, fn challenge ->
      current = Accounts.lock_user!(challenge.user_id)

      with true <- current.active and current.security_version == challenge.security_version,
           {:ok, user} <-
             current
             |> User.changeset(%{email: challenge.email})
             |> Ecto.Changeset.put_change(:email_verified_at, DateTime.utc_now())
             |> Repo.update() do
        if current.email != user.email, do: Accounts.bump_security!(user)
        Audit.record("email.verified", user)
        {:ok, user}
      else
        false -> {:error, :invalid_challenge}
        error -> error
      end
    end)
  end

  def reset(token, password) do
    consume("reset", token, fn c ->
      user = Accounts.lock_user!(c.user_id)

      with true <-
             user.active and user.security_version == c.security_version and user.email == c.email and
               not is_nil(user.email_verified_at),
           {:ok, _} <- Accounts.set_password(user, password) do
        Audit.record("password.recovered", user)
        {:ok, user}
      else
        false -> {:error, :invalid_challenge}
        error -> error
      end
    end)
  end

  def valid_challenge?(purpose, token) when is_binary(token),
    do: Repo.exists?(live(purpose, token))

  def valid_challenge?(_, _), do: false

  defp consume(purpose, token, fun) when is_binary(token) and byte_size(token) == 43 do
    Repo.transact(fn ->
      with %Challenge{} = c <- Repo.one(lock(live(purpose, token), "FOR UPDATE")),
           {:ok, result} <- fun.(c) do
        Repo.update!(
          Ecto.Changeset.change(c, used_at: DateTime.utc_now(), encrypted_message: nil)
        )

        {:ok, result}
      else
        nil -> {:error, :invalid_challenge}
        error -> error
      end
    end)
  end

  defp consume(_, _, _), do: {:error, :invalid_challenge}

  defp live(purpose, token) do
    from c in Challenge,
      where:
        c.purpose == ^purpose and c.digest == ^Transactions.digest(token) and is_nil(c.used_at) and
          c.expires_at > ^DateTime.utc_now()
  end

  defp create_verified(email, name) do
    with {:ok, user} <- Accounts.create_user(%{email: email, name: name}),
         do: user |> Ecto.Changeset.change(email_verified_at: DateTime.utc_now()) |> Repo.update()
  end

  defp issue(purpose, email, user, external_handle \\ nil) do
    cond do
      !Notifications.available?() ->
        {:error, :mail_unavailable}

      byte_size(email) > 254 or !Regex.match?(~r/\A[^\s@]+@[^\s@]+\z/, email) ->
        {:error, :invalid_email}

      true ->
        token = Transactions.random()

        {ttl, path} =
          case purpose do
            "invite" ->
              {Policy.seconds(:invite), "/invitations/" <> token}

            "verify" ->
              {Policy.seconds(:verify), "/email/verify/" <> token}

            "reset" ->
              {Policy.seconds(:reset), "/password/reset/" <> token}

            "external_email" ->
              {Policy.seconds(:transaction),
               "/login/onboarding?" <>
                 URI.encode_query(%{attempt: external_handle, verification: token})}
          end

        c = %Challenge{
          purpose: purpose,
          email: email,
          subject: subject(external_handle),
          user_id: user && user.id,
          security_version: user && user.security_version,
          digest: Transactions.digest(token),
          expires_at: DateTime.add(DateTime.utc_now(), ttl),
          encrypted_message: Settings.Encryption.encrypt(Backplane.WebOrigins.api_url(path))
        }

        Repo.transact(fn ->
          with :ok <- RateLimit.take("mail:" <> purpose, email, 5),
               {:ok, c} <- Repo.insert(c),
               {:ok, _} <- Notifications.enqueue(c.id),
               do: {:ok, :queued}
        end)
    end
  end

  defp subject(nil), do: nil
  defp subject(handle), do: handle |> Transactions.digest() |> Base.encode16()
  defp normalize(email) when is_binary(email), do: email |> String.trim() |> String.downcase()
  defp normalize(_), do: ""
end
