defmodule Backplane.Auth.MFATest do
  use Backplane.Auth.DataCase, async: false

  alias Backplane.Auth.{Accounts, Audit, Authentication, MFA}
  alias Backplane.Auth.MFA.Factor
  alias Backplane.Auth.Schemas.User

  @password "example password"

  test "admin confirmation enables MFA, revokes sessions and audits the operator" do
    user = user!("alice@example.com")
    {:ok, %{session: session, token: token}} = Accounts.create_session(user)

    assert {:ok, %{id: id, secret: setup_key}} = MFA.start_admin_enrollment(user)
    assert {:ok, ^id} = Ecto.UUID.cast(id)
    assert %Factor{secret: encrypted_secret} = Repo.get!(Factor, user.id)
    refute encrypted_secret == Base.decode32!(setup_key, padding: false)
    refute MFA.enabled?(user.id)

    assert {:error, :not_found} = MFA.pending(user, session)
    assert {:error, :enrollment_in_progress} = MFA.enroll(user, session)
    assert {:error, :not_enrolled} = MFA.disable(user, session)
    assert {:error, :invalid_code} = MFA.confirm_admin_enrollment(user, id, "invalid")
    assert {:ok, _} = Accounts.get_session_by_token(token)

    assert {:ok, codes} = MFA.confirm_admin_enrollment(user, id, code_for(setup_key))
    assert length(codes) == 10
    assert MFA.enabled?(user.id)
    assert {:error, :not_found} = Accounts.get_session_by_token(token)
    assert length(Accounts.list_sessions()) == 1
    assert {:error, :already_enrolled} = MFA.start_admin_enrollment(user)
    assert {:error, :invalid_enrollment} = MFA.cancel_admin_enrollment(user, id)

    assert {:error, :invalid_enrollment} =
             MFA.confirm_admin_enrollment(user, id, code_for(setup_key))

    assert [event] = Audit.list_events(event_type: "mfa.enrolled")
    assert event.actor_type == "admin_ui"
    assert event.actor_id == "backplane_admin"
    assert event.target_type == "auth_user"
    assert event.target_id == user.id
    assert event.metadata == %{}

    {:ok, login} = Authentication.start_login("browser", nil)

    assert {:mfa_required, challenge} =
             Authentication.password(login, "browser", user.email, @password, %{})

    assert {:ok, %{session: %{amr: ["pwd", "recovery_code"]}}} =
             Authentication.mfa(challenge, "browser", hd(codes), %{})
  end

  test "setup handles only affect a live pending factor for the selected user" do
    user = user!("alice@example.com")
    other = user!("bob@example.com")
    {:ok, %{session: session}} = Accounts.create_session(user)
    assert {:ok, public_key} = MFA.enroll(user, session)
    assert {:error, :enrollment_in_progress} = MFA.start_admin_enrollment(user)
    assert {:ok, ^public_key} = MFA.pending(user, session)
    assert {:ok, :ok} = MFA.cancel(user, session)

    assert {:ok, %{id: id, secret: setup_key}} = MFA.start_admin_enrollment(user)
    assert {:error, :enrollment_in_progress} = MFA.start_admin_enrollment(user)
    assert {:error, :invalid_enrollment} = MFA.cancel_admin_enrollment(other, id)
    assert {:error, :invalid_enrollment} = MFA.cancel_admin_enrollment(user, Ecto.UUID.generate())

    Factor
    |> Repo.get!(user.id)
    |> change(expires_at: DateTime.add(DateTime.utc_now(), -1))
    |> Repo.update!()

    assert {:error, :invalid_enrollment} =
             MFA.confirm_admin_enrollment(user, id, code_for(setup_key))

    assert {:error, :invalid_enrollment} = MFA.cancel_admin_enrollment(user, id)
    assert {:ok, %{id: replacement}} = MFA.start_admin_enrollment(user)
    refute replacement == id
    assert {:error, :invalid_enrollment} = MFA.cancel_admin_enrollment(user, id)
    assert {:ok, :ok} = MFA.cancel_admin_enrollment(user, replacement)
    refute Repo.get(Factor, user.id)
  end

  test "confirmation respects the per-user limit and inactive accounts cannot be enrolled" do
    user = user!("alice@example.com")
    assert {:ok, %{id: id, secret: setup_key}} = MFA.start_admin_enrollment(user)

    # Saturate the current and adjacent fixed windows to keep this test independent of timing.
    window = div(System.system_time(:second), 300)
    bucket = :crypto.hash(:sha256, ["enrollment", 0, user.id])

    Repo.insert_all("auth_rate_windows", [
      %{bucket: bucket, starts_at: window, requests: 10},
      %{bucket: bucket, starts_at: window + 1, requests: 10}
    ])

    assert {:error, :rate_limited} =
             MFA.confirm_admin_enrollment(user, id, code_for(setup_key))

    refute MFA.enabled?(user.id)
    assert {:ok, _disabled} = Accounts.disable_user(user)
    assert {:error, :inactive} = MFA.start_admin_enrollment(user)
    assert {:error, :inactive} = MFA.cancel_admin_enrollment(user, id)
    assert {:error, :not_found} = MFA.start_admin_enrollment(%User{id: Ecto.UUID.generate()})
  end

  defp user!(email) do
    {:ok, user} = Accounts.create_user_with_password(%{email: email, name: email}, @password)
    user
  end

  defp code_for(setup_key) do
    secret = Base.decode32!(setup_key, padding: false)
    MFA.totp(secret, div(System.system_time(:second), 30))
  end
end
