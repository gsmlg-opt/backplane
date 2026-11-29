defmodule Backplane.Auth.AuthenticationTest do
  use Backplane.Auth.DataCase, async: false
  import Backplane.Auth.Fixtures
  alias Backplane.Auth.{Accounts, Authentication, Lifecycle, MFA, RBAC}
  alias Backplane.Repo

  @password "correct horse battery staple"

  test "a one-time browser-bound login establishes the session and records actual authentication" do
    user = auth_user_fixture!()
    {:ok, token} = Authentication.start_login("one", nil)

    assert {:error, :invalid_transaction} =
             Authentication.password(token, "other", user.email, @password, %{})

    assert {:ok, result} = Authentication.password(token, "one", user.email, @password, %{})
    assert ["pwd"] == result.session.amr
    assert result.session.authenticated_at

    assert {:error, :invalid_transaction} =
             Authentication.password(token, "one", user.email, @password, %{})
  end

  test "TOTP uses the RFC 6238 SHA-1 test vector truncated to six decimal digits" do
    assert MFA.totp("12345678901234567890", 1) == "287082"
  end

  test "recovery does not turn off TOTP and the previous browser credential is no longer active" do
    Application.put_env(:backplane_auth, :mailbox, self())
    on_exit(fn -> Application.delete_env(:backplane_auth, :mailbox) end)
    user = auth_user_fixture!()
    Repo.update!(Ecto.Changeset.change(user, email_verified_at: DateTime.utc_now()))
    {:ok, handle} = Authentication.start_login("one", nil)
    {:ok, result} = Authentication.password(handle, "one", user.email, @password, %{})
    {:ok, secret} = MFA.enroll(user, result.session)

    {:ok, codes} =
      MFA.confirm(
        user,
        result.session,
        MFA.totp(Base.decode32!(secret, padding: false), div(System.system_time(:second), 30))
      )

    assert length(codes) == 10
    assert {:error, :not_found} = Accounts.get_session_by_token(result.token)
    assert :ok = Lifecycle.forgot(user.email)
    assert_receive {:backplane_account_mail, _, url}
    token = url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()
    assert {:ok, _} = Lifecycle.reset(token, "a different long password")
    assert {:error, :invalid_challenge} = Lifecycle.reset(token, @password)
    {:ok, handle} = Authentication.start_login("one", nil)

    assert {:mfa_required, h} =
             Authentication.password(handle, "one", user.email, "a different long password", %{})

    assert {:ok, %{session: %{amr: ["pwd", "recovery_code"]}}} =
             Authentication.mfa(h, "one", hd(codes), %{})

    assert_receive {:backplane_account_mail, _, notice}
    assert notice =~ "A recovery code was used"
    refute notice =~ hd(codes)
  end

  test "a public account with the admin role can sign in with its password" do
    user = auth_user_fixture!()
    assert :ok = RBAC.seed_system_roles()
    role = RBAC.get_role("admin")
    assert {:ok, _} = RBAC.assign_user_role(user, role)
    {:ok, login} = Authentication.start_login("browser", nil)

    assert {:ok, %{session: %{amr: ["pwd"]}}} =
             Authentication.password(login, "browser", user.email, @password, %{})
  end

  test "the final public account with the admin role can be demoted and disabled" do
    user = auth_user_fixture!()
    {:ok, login} = Authentication.start_login("browser", nil)

    assert {:ok, %{session: session}} =
             Authentication.password(login, "browser", user.email, @password, %{})

    {:ok, secret} = MFA.enroll(user, session)
    step = div(System.system_time(:second), 30)
    code = MFA.totp(Base.decode32!(secret, padding: false), step)
    assert {:ok, _} = MFA.confirm(user, session, code)

    assert :ok = RBAC.seed_system_roles()
    role = RBAC.get_role("admin")
    assert {:ok, _} = RBAC.assign_user_role(user, role)
    assert {:ok, _} = RBAC.revoke_user_role(user, role)
    assert {:ok, _} = RBAC.assign_user_role(user, role)
    assert {:ok, %{active: false}} = Accounts.disable_user(user)
  end
end
