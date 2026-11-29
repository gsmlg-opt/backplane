defmodule Backplane.Admin.UserTotpLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Admin.Audit, as: AdminAudit
  alias Backplane.Auth.{Accounts, Audit, Authentication, MFA}

  @path "/auth/rbac/users"
  @password "disposable test password"
  @modal "#auth-user-totp-modal"
  @form "#auth-user-totp-form"
  @recovery_codes "#auth-user-totp-recovery-codes"

  test "only active unenrolled users can start setup, and cancel discards an unfinished setup",
       %{conn: conn} do
    user = user!("pending@example.test")
    disabled = user!("disabled@example.test", false)
    {:ok, view, html} = live(conn, @path)

    assert has_element?(view, setup_button(user))
    refute has_element?(view, setup_button(disabled))
    refute has_element?(view, @modal)
    refute String.contains?(html, "data:image/png;base64,")

    setup = open_setup(view, user)
    key = setup_key(setup)
    secret = decode_secret(key)
    assert has_element?(view, "#cancel-auth-user-totp", "Cancel")
    assert has_element?(view, "#auth-user-totp-code")

    retry = submit_code(view, invalid_code(secret))
    assert has_element?(view, @form)
    assert has_element?(view, "#auth-user-totp-code[aria-invalid='true']")
    unless setup_key(retry) == key, do: flunk("An incorrect code replaced the setup key")
    refute MFA.enabled?(user.id)
    assert AdminAudit.list(%{action: "auth_user.enroll_totp"}) == []

    closed = render_hook(view, "cancel", %{})
    refute has_element?(view, @modal)
    assert_no_secrets(closed, [key])
    refute MFA.enabled?(user.id)

    restarted = open_setup(view, user)
    new_key = setup_key(restarted)
    decode_secret(new_key)
    if new_key == key, do: flunk("Reopening setup reused the cancelled key")
    assert_no_secrets(restarted, [key])
  end

  test "confirmation enables TOTP, reveals recovery codes once, and protects public sign-in",
       %{conn: conn} do
    {:ok, user} =
      Accounts.create_user_with_password(
        %{email: "enrolling@example.test", name: "Test User"},
        @password
      )

    {:ok, %{token: previous_token}} = Accounts.create_session(user)
    {:ok, view, _html} = live(conn, @path)

    key = view |> open_setup(user) |> setup_key()
    secret = decode_secret(key)
    step = current_step()
    confirmed = submit_code(view, MFA.totp(secret, step))

    assert has_element?(view, "#auth-user-totp-#{user.id}", "Enabled")
    refute has_element?(view, setup_button(user))
    refute has_element?(view, @form)
    assert has_element?(view, "#done-auth-user-totp", "Done")
    assert_no_secrets(confirmed, [key])

    codes = recovery_codes(confirmed)
    assert length(codes) == 10
    assert length(Enum.uniq(codes)) == 10
    assert MFA.enabled?(user.id)
    assert {:error, :not_found} = Accounts.get_session_by_token(previous_token)

    {:ok, refreshed, fresh_html} = live(recycle(conn), @path)
    assert has_element?(refreshed, "#auth-user-totp-#{user.id}", "Enabled")
    refute has_element?(refreshed, @recovery_codes)
    assert_no_secrets(fresh_html, [key | codes])

    closed = render_hook(view, "cancel", %{})
    refute has_element?(view, @modal)
    assert_no_secrets(closed, [key | codes])

    assert_mfa_login(user, "authenticator", MFA.totp(secret, step + 1), "otp")

    recovery = hd(codes)
    assert_mfa_login(user, "recovery", recovery, "recovery_code")
    retry = start_mfa_login(user, "consumed-recovery")

    unless match?(
             {:error, :invalid_code},
             Authentication.mfa(retry, "consumed-recovery", recovery, %{})
           ),
           do: flunk("A consumed recovery code could sign in again")

    assert_enrollment_audits(user.id, [key | codes])
  end

  defp user!(email, active \\ true) do
    {:ok, user} = Accounts.create_user(%{email: email, name: "Test User", active: active})
    user
  end

  defp setup_button(user), do: "#setup-auth-user-totp-#{user.id}"

  defp open_setup(view, user) do
    html = view |> element(setup_button(user)) |> render_click()
    assert has_element?(view, @modal)
    assert has_element?(view, @modal <> ~s( img[src^="data:image/png;base64,"]))
    html
  end

  defp setup_key(html) do
    html
    |> Floki.parse_fragment!()
    |> Floki.find(@modal <> " dd code")
    |> Floki.text()
    |> String.trim()
  end

  defp decode_secret(key) do
    case Base.decode32(key, padding: false) do
      {:ok, bytes} when byte_size(bytes) == 20 -> bytes
      _ -> flunk("The setup modal did not display a valid manual key")
    end
  end

  defp current_step, do: div(System.system_time(:second), 30)

  defp invalid_code(secret) do
    step = current_step()
    valid = MapSet.new((step - 2)..(step + 2), &MFA.totp(secret, &1))
    Enum.find(~w(000000 111111 222222 333333 444444 555555), &(not MapSet.member?(valid, &1)))
  end

  defp submit_code(view, code) do
    view |> form(@form, totp: %{code: code}) |> render_submit()
  end

  defp recovery_codes(html) do
    html
    |> Floki.parse_fragment!()
    |> Floki.find(@recovery_codes <> " li")
    |> Enum.map(&(Floki.text(&1) |> String.trim()))
  end

  defp assert_no_secrets(text, values) do
    if Enum.any?(values, &String.contains?(text, &1)),
      do: flunk("Sensitive TOTP data appeared outside its intended display")
  end

  defp start_mfa_login(user, binding) do
    {:ok, login} = Authentication.start_login(binding, nil)

    case Authentication.password(login, binding, user.email, @password, %{}) do
      {:mfa_required, handle} -> handle
      _ -> flunk("The public password login did not require MFA")
    end
  end

  defp assert_mfa_login(user, binding, code, method) do
    handle = start_mfa_login(user, binding)

    unless match?(
             {:ok, %{session: %{amr: ["pwd", ^method]}}},
             Authentication.mfa(handle, binding, code, %{})
           ),
           do: flunk("The public MFA challenge rejected an unused code")
  end

  defp assert_enrollment_audits(user_id, values) do
    admin_events = AdminAudit.list(%{action: "auth_user.enroll_totp"})
    auth_events = Audit.list_events(event_type: "mfa.enrolled")

    assert_no_secrets(inspect([admin_events, auth_events]), values)
    assert [%{target_type: "auth_user", target_id: ^user_id}] = admin_events

    assert [%{actor_type: "admin_ui", target_type: "auth_user", target_id: ^user_id}] =
             auth_events
  end
end
