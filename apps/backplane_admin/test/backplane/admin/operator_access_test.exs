defmodule Backplane.Admin.OperatorAccessTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Auth.{Accounts, Audit, RBAC}

  test "the admin dashboard opens without a user account", %{conn: conn} do
    assert Accounts.list_users() == []
    assert redirected_to(get(conn, "/")) == "/dashboard/overview"
    assert html_response(get(conn, "/dashboard/overview"), 200) =~ "Dashboard"
  end

  test "the trusted operator can manage public accounts without signing in", %{conn: conn} do
    {:ok, view, _} = live(conn, "/auth/rbac/users")
    email = "first-public-user@example.test"

    view |> element("#add-auth-user") |> render_click()

    assert view
           |> form("#auth-user-form",
             user: %{email: email, name: "First User", password: "a public account password"}
           )
           |> render_submit() =~ email

    assert [%{id: id, email: ^email}] = Accounts.list_users()
    assert %{id: role_id, label: "default user"} = RBAC.get_role("default_user")
    assert [%{user_id: ^id, role_id: ^role_id}] = RBAC.list_user_roles()

    assert [%{actor_type: "admin_ui", actor_id: "backplane_admin", target_id: ^id}] =
             Audit.list_events(event_type: "user.created")
  end
end
