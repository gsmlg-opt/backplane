defmodule Backplane.Api.Auth.AccountPortalTest do
  use Backplane.Api.ConnCase, async: false

  alias Backplane.Auth.{Accounts, Lifecycle, MFA}
  alias Backplane.Repo

  @password "test-password-only"

  test "fresh browser signs in with a native form, updates the profile, and signs out",
       %{conn: conn} do
    assert {:ok, user} =
             Accounts.create_user(%{email: "portal@example.test", name: "Portal User"})

    assert {:ok, _credential} = Accounts.set_password(user, @password)

    for path <- ["/", "/docs", "/docs/mcp"] do
      assert conn |> recycle() |> get(path) |> html_response(200) =~ ~s(href="/login")
    end

    login = get(conn, "/login")
    assert get_resp_header(login, "cache-control") == ["no-store"]
    assert get_resp_header(login, "referrer-policy") == ["no-referrer"]

    login_fields = form_fields(login, "#login-form")
    assert Map.has_key?(login_fields, "_csrf_token")
    assert Map.has_key?(login_fields, "login_transaction")

    assert document(login)
           |> Floki.find("label[for=login-password]")
           |> Floki.text()
           |> String.trim() == "Password"

    assert Floki.find(document(login), "#login-password[minlength]") == []

    signed_in =
      login
      |> recycle()
      |> put_private(:plug_skip_csrf_protection, false)
      |> post(
        "/login",
        Map.merge(login_fields, %{"email" => user.email, "password" => @password})
      )

    assert redirected_to(signed_in, 303) == "/account"
    assert is_binary(token = get_session(signed_in, :auth_session_token))
    assert {:ok, _session} = Accounts.get_session_by_token(token)

    assert signed_in |> recycle() |> get("/docs") |> html_response(200) =~ ~s(href="/account")

    account = signed_in |> recycle() |> get("/account")
    assert html_response(account, 200) =~ "Portal User"
    assert html_response(account, 200) =~ ~s(href="/account/sessions")

    profile = account |> recycle() |> get("/account/profile")
    profile_fields = form_fields(profile, ~s(form[action="/account/profile"]))

    saved =
      profile
      |> recycle()
      |> post("/account/profile", Map.put(profile_fields, "name", "Updated name"))

    assert redirected_to(saved, 303) == "/account/profile"
    assert Accounts.get_user(user.id).name == "Updated name"

    logout_fields = form_fields(account, ~s(form[action="/logout"]))
    signed_out = account |> recycle() |> post("/logout", logout_fields)

    assert redirected_to(signed_out, 303) == "/login"
    assert {:error, :not_found} = Accounts.get_session_by_token(token)

    assert signed_out |> recycle() |> get("/account") |> redirected_to(303) == "/login"
  end

  test "session controls list and revoke the signed-in user's sessions",
       %{conn: conn} do
    {:ok, user} = Accounts.create_user(%{email: "owner@example.test"})
    {:ok, other_user} = Accounts.create_user(%{email: "other@example.test"})
    {:ok, %{token: current}} = Accounts.create_session(user, %{user_agent: "Current device"})

    {:ok, %{session: owned, token: owned_token}} =
      Accounts.create_session(user, %{user_agent: "Second device"})

    {:ok, %{token: other_token}} =
      Accounts.create_session(other_user, %{user_agent: "Different account browser"})

    browser = conn |> init_test_session(auth_session_token: current)
    sessions = get(browser, "/account/sessions")
    assert html_response(sessions, 200) =~ "Current session"
    assert html_response(sessions, 200) =~ "Second device"
    refute html_response(sessions, 200) =~ "Different account browser"

    revoked =
      post(
        browser,
        "/account/sessions/#{owned.id}/revoke",
        form_fields(sessions, ~s(form[action="/account/sessions/#{owned.id}/revoke"]))
      )

    assert redirected_to(revoked, 303) == "/account/sessions"
    assert {:error, :not_found} = Accounts.get_session_by_token(owned_token)
    assert {:ok, _session} = Accounts.get_session_by_token(current)
    assert {:ok, _session} = Accounts.get_session_by_token(other_token)
  end

  test "account security accepts an eight-character replacement password", %{conn: conn} do
    {:ok, user} = Accounts.create_user(%{email: "password-change@example.test"})
    {:ok, _} = Accounts.set_password(user, @password)
    {:ok, %{token: token}} = Accounts.create_session(user)
    browser = init_test_session(conn, auth_session_token: token)
    security = get(browser, "/account/security")
    path = "/account/security/password"
    fields = form_fields(security, ~s(form[action="#{path}"]))

    assert Floki.find(document(security), "#security-password[minlength='8']") != []

    rejected = post(browser, path, Map.put(fields, "password", "abcdefg"))
    assert html_response(rejected, 422) =~ "at least 8 characters"
    assert {:ok, _} = Accounts.get_session_by_token(token)

    saved = post(browser, path, Map.put(fields, "password", "abcdefgh"))
    assert redirected_to(saved, 303) == "/login"
    assert {:error, :not_found} = Accounts.get_session_by_token(token)
    assert {:ok, _} = Accounts.authenticate(user.email, "abcdefgh")
  end

  test "authenticator setup allows both a six-digit code and a recovery code on later sign-ins",
       %{conn: conn} do
    {:ok, user} = Accounts.create_user(%{email: "mfa@example.test"})
    {:ok, _credential} = Accounts.set_password(user, @password)
    {:ok, %{token: token}} = Accounts.create_session(user)
    browser = conn |> init_test_session(auth_session_token: token)

    assert browser |> post("/account/security/totp") |> redirected_to(303) == "/account/security"

    enrollment = get(browser, "/account/security")
    form = ~s(form[action="/account/security/totp/confirm"])

    assert document(enrollment) |> Floki.find(~s(img[src^="data:image/png;base64,"])) |> length() ==
             1

    secret = enrollment |> document() |> Floki.find("dd code") |> Floki.text()
    secret = Base.decode32!(secret, padding: false)
    code = MFA.totp(secret, div(System.system_time(:second), 30))

    enrolled =
      post(
        browser,
        "/account/security/totp/confirm",
        Map.put(form_fields(enrollment, form), "code", code)
      )

    assert html_response(enrolled, 200) =~ "Save your recovery codes"
    assert get_resp_header(enrolled, "cache-control") == ["no-store"]

    assert [recovery | _] =
             document(enrolled) |> Floki.find("li code, main ul li") |> Enum.map(&Floki.text/1)

    assert byte_size(recovery) == 22
    assert MFA.enabled?(user.id)

    challenge = mfa_challenge(user.email)
    fields = challenge |> form_fields("#mfa-form") |> Map.put("code", recovery)
    complete = challenge |> recycle() |> post("/login/mfa", fields)
    assert redirected_to(complete, 303) == "/account"
    assert complete |> recycle() |> get("/account") |> html_response(200) =~ "My account"

    challenge = mfa_challenge(user.email)
    step = div(System.system_time(:second), 30)

    # Age the enrollment step to simulate the next login without waiting for a clock tick.
    MFA.Factor
    |> Repo.get!(user.id)
    |> Ecto.Changeset.change(last_step: step - 1)
    |> Repo.update!()

    fields = challenge |> form_fields("#mfa-form") |> Map.put("code", MFA.totp(secret, step))
    complete = challenge |> recycle() |> post("/login/mfa", fields)
    assert redirected_to(complete, 303) == "/account"

    assert {:ok, %{amr: ["pwd", "otp"]}} =
             Accounts.get_session_by_token(get_session(complete, :auth_session_token))
  end

  test "opening an invitation displays a form and accepting it creates an account", %{conn: conn} do
    previous = Application.get_env(:backplane_auth, :mailbox)
    Application.put_env(:backplane_auth, :mailbox, self())

    on_exit(fn ->
      if previous do
        Application.put_env(:backplane_auth, :mailbox, previous)
      else
        Application.delete_env(:backplane_auth, :mailbox)
      end
    end)

    email = "invited@example.test"
    assert {:ok, :queued} = Lifecycle.invite(email)
    assert_receive {:backplane_account_mail, ^email, url}
    path = URI.parse(url).path
    token = Path.basename(path)

    invitation = get(conn, path)
    assert html_response(invitation, 200) =~ "Accept your invitation"
    assert Floki.find(document(invitation), "#new-password[minlength='8']") != []
    assert Lifecycle.valid_challenge?("invite", token)

    fields =
      invitation
      |> form_fields(~s(form[action="#{path}"]))
      |> Map.merge(%{"name" => "Invitee", "password" => "abcdefgh"})

    accepted = invitation |> recycle() |> post(path, fields)
    assert html_response(accepted, 200) =~ "Account created"
    refute Lifecycle.valid_challenge?("invite", token)
    assert {:ok, user} = Accounts.authenticate(email, "abcdefgh")
    assert %DateTime{} = user.email_verified_at
  end

  defp mfa_challenge(email) do
    login = get(build_conn(), "/login")

    fields =
      Map.merge(form_fields(login, "#login-form"), %{"email" => email, "password" => @password})

    challenged = login |> recycle() |> post("/login", fields)
    path = redirected_to(challenged, 303)

    assert URI.parse(path).path == "/login/mfa"
    refute get_session(challenged, :auth_session_token)
    assert challenged |> recycle() |> get("/account") |> redirected_to(303) == "/login"

    challenged |> recycle() |> get(path)
  end

  defp document(conn) do
    conn.resp_body |> Floki.parse_document!()
  end

  defp form_fields(conn, selector) do
    conn
    |> document()
    |> Floki.find(selector <> " input[type=hidden]")
    |> Map.new(fn input ->
      {[name], [value]} = {Floki.attribute(input, "name"), Floki.attribute(input, "value")}
      {name, value}
    end)
  end
end
