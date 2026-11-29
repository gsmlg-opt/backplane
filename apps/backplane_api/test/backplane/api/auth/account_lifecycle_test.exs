defmodule Backplane.Api.Auth.AccountLifecycleTest do
  use Backplane.Api.ConnCase, async: false
  alias Backplane.Auth.{Accounts, Lifecycle}
  alias Backplane.Auth.Schemas.User
  alias Backplane.{Repo, Settings}

  setup do
    prior = Application.get_env(:backplane_auth, :mailbox)
    Application.put_env(:backplane_auth, :mailbox, self())

    on_exit(fn ->
      if prior,
        do: Application.put_env(:backplane_auth, :mailbox, prior),
        else: Application.delete_env(:backplane_auth, :mailbox)
    end)

    :ok
  end

  test "registration verification and recovery require a separate POST and consume each message once",
       %{conn: conn} do
    key = "auth.registration.open"
    original = Settings.get(key)
    :ok = Settings.set(key, true)
    on_exit(fn -> :ets.insert(:backplane_settings, {key, original}) end)
    email = "lifecycle@example.test"
    page = get(conn, "/register")

    assert html_response(page, 200) =~ ~s(minlength="8")
    attrs = %{"email" => email, "password" => "abcdefg", "name" => "Example"}
    assert html_response(submit(page, "/register", attrs), 422) =~ "at least 8 characters"
    refute Repo.get_by(User, email: email)

    registered = submit(page, "/register", Map.put(attrs, "password", "abcdefgh"))
    assert html_response(registered, 200) =~ "Check your email"
    assert_receive {:backplane_account_mail, ^email, verify}
    path = URI.parse(verify).path
    preview = get(recycle(conn), path)
    user = Repo.get_by!(User, email: email)
    refute user.email_verified_at
    assert html_response(submit(preview, path, %{}), 200) =~ "verified"
    assert Accounts.get_user(user.id).email_verified_at
    assert get(recycle(conn), path).status == 400
    {:ok, %{token: previous}} = Accounts.create_session(user)
    recovery = get(recycle(conn), "/password/forgot")
    known = submit(recovery, "/password/forgot", %{"email" => email})
    unknown = submit(recovery, "/password/forgot", %{"email" => "missing@example.test"})

    assert html_response(known, 200)
           |> Floki.parse_document!()
           |> Floki.find("main")
           |> Floki.text() ==
             html_response(unknown, 200)
             |> Floki.parse_document!()
             |> Floki.find("main")
             |> Floki.text()

    assert_receive {:backplane_account_mail, ^email, reset}
    path = URI.parse(reset).path
    preview = get(recycle(conn), path)
    assert html_response(preview, 200) =~ ~s(minlength="8")
    assert Lifecycle.valid_challenge?("reset", Path.basename(path))

    assert submit(preview, path, %{"password" => "ijklmnop"}).status in [200, 303]

    assert {:error, :not_found} = Accounts.get_session_by_token(previous)
    assert {:ok, _} = Accounts.authenticate(email, "ijklmnop")
    assert get(recycle(conn), path).status == 400
  end

  defp submit(page, path, extra) do
    [csrf] =
      page
      |> html_response(200)
      |> Floki.parse_document!()
      |> Floki.find("form[action='#{path}'] input[name='_csrf_token']")
      |> Floki.attribute("value")

    page |> recycle() |> post(path, Map.put(extra, "_csrf_token", csrf))
  end
end
