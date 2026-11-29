defmodule Backplane.Auth.AccountsTest do
  use Backplane.Auth.DataCase, async: false

  alias Backplane.Auth
  alias Backplane.Auth.Lifecycle.Challenge
  alias Backplane.Auth.Schemas.{PasswordCredential, Session, User, UserRole}

  describe "create_user/1" do
    test "creates a local user with normalized email" do
      assert {:ok, %User{} = user} =
               Auth.Accounts.create_user(%{
                 email: "  Alice@Example.COM ",
                 name: "Alice",
                 active: true
               })

      assert user.email == "alice@example.com"
      assert user.name == "Alice"
      assert user.active
    end

    test "enforces unique normalized email" do
      assert {:ok, _user} = Auth.Accounts.create_user(%{email: "alice@example.com"})

      assert {:error, changeset} =
               Auth.Accounts.create_user(%{email: " ALICE@example.com "})

      assert %{email: [_message]} = errors_on(changeset)
    end
  end

  describe "create_user_with_password/2" do
    test "creates an active user who can authenticate with a simple eight-character password" do
      email = "alice@example.com"
      password = "11111111"

      assert {:ok, %User{id: id, active: true, name: "Alice"}} =
               Auth.Accounts.create_user_with_password(
                 %{"email" => " Alice@Example.COM ", "name" => "Alice"},
                 password
               )

      assert {:ok, %User{id: ^id}} = Auth.Accounts.authenticate(email, password)
    end

    test "leaves no user behind when the password is invalid" do
      attrs = %{email: "alice@example.com", name: "Alice"}

      for password <- [nil, "1111111", String.duplicate("🚀", 7), String.duplicate("🚀", 19)] do
        assert {:error, changeset} = Auth.Accounts.create_user_with_password(attrs, password)
        assert %{password: [_message]} = errors_on(changeset)
        assert Auth.Accounts.list_users() == []
      end
    end

    test "validates the name and returns duplicate emails on the email field" do
      email = "alice@example.com"
      password = "correct horse battery staple"

      assert {:error, changeset} =
               Auth.Accounts.create_user_with_password(%{email: email}, password)

      assert %{name: [_message]} = errors_on(changeset)
      assert Auth.Accounts.list_users() == []

      user = user!(email)

      assert {:error, changeset} =
               Auth.Accounts.create_user_with_password(
                 %{email: " ALICE@EXAMPLE.COM ", name: "Another Alice"},
                 password
               )

      assert %{email: [_message]} = errors_on(changeset)
      assert [^user] = Auth.Accounts.list_users()
      assert {:error, :invalid_credentials} = Auth.Accounts.authenticate(email, password)
    end

    test "adds selected roles once and rolls back creation for unrecognized roles" do
      attrs = %{email: "alice@example.com", name: "Alice"}
      password = "correct horse battery staple"
      reader = role!("reader")
      writer = role!("writer")
      default = Auth.RBAC.get_role("default_user")

      assert {:error, changeset} =
               Auth.Accounts.create_user_with_password(attrs, password, [
                 reader.id,
                 Ecto.UUID.generate()
               ])

      assert %{role_ids: [_message]} = errors_on(changeset)
      assert Auth.Accounts.list_users() == []

      assert {:ok, user} =
               Auth.Accounts.create_user_with_password(attrs, password, [
                 default.id,
                 reader.id,
                 writer.id,
                 reader.id
               ])

      assert MapSet.new(user_role_ids(user)) == MapSet.new([reader.id, writer.id])
    end
  end

  describe "update_user/4" do
    test "renaming preserves verification and sessions, while changing email invalidates both" do
      user =
        "alice@example.com"
        |> user!()
        |> change(email_verified_at: DateTime.utc_now())
        |> Repo.update!()

      {:ok, %{token: session_token}} = Auth.Accounts.create_session(user)
      role_ids = user_role_ids(user)
      verify_token = challenge!(user, "verify", "pending@example.com")
      reset_token = challenge!(user, "reset", user.email)

      assert {:ok, renamed} =
               Auth.Accounts.update_user(
                 user,
                 %{email: " ALICE@EXAMPLE.COM ", name: "Alice New"},
                 [],
                 role_ids
               )

      assert renamed.email_verified_at == user.email_verified_at
      assert renamed.security_version == user.security_version
      assert {:ok, _session} = Auth.Accounts.get_session_by_token(session_token)

      assert {:ok, updated} =
               Auth.Accounts.update_user(
                 renamed,
                 %{email: " new@example.com ", name: renamed.name, active: false},
                 [],
                 role_ids
               )

      assert updated.id == user.id
      assert updated.active
      assert updated.email == "new@example.com"
      assert is_nil(updated.email_verified_at)
      assert updated.security_version == user.security_version + 1
      assert {:error, :not_found} = Auth.Accounts.get_session_by_token(session_token)
      assert {:error, :invalid_challenge} = Auth.Lifecycle.verify_email(verify_token)

      assert {:error, :invalid_challenge} =
               Auth.Lifecycle.reset(reset_token, "correct horse battery staple")
    end

    test "updates roles without recreating unchanged assignments or revoking sessions" do
      user = user!("alice@example.com")
      role_ids = user_role_ids(user)
      reader = role!("reader")
      writer = role!("writer")
      {:ok, %{token: session_token}} = Auth.Accounts.create_session(user)
      attrs = %{email: user.email, name: user.name}

      assert {:ok, updated} =
               Auth.Accounts.update_user(user, attrs, [reader.id, writer.id], role_ids)

      assert assignments = user_roles(user)
      assert MapSet.new(Enum.map(assignments, & &1.role_id)) == MapSet.new([reader.id, writer.id])

      current_roles = user_role_ids(user)

      assert {:ok, _} =
               Auth.Accounts.update_user(updated, attrs, [writer.id, reader.id], current_roles)

      assert assignments == user_roles(user)
      assert {:ok, _session} = Auth.Accounts.get_session_by_token(session_token)

      assert {:ok, _} = Auth.Accounts.update_user(updated, attrs, [], user_role_ids(user))
      assert %{id: default_id} = Auth.RBAC.get_role("default_user")
      assert user_role_ids(user) == [default_id]
    end

    test "rejects duplicate emails and stale profiles or role selections atomically" do
      user = user!("alice@example.com")
      other = user!("bob@example.com")
      prior_roles = user_role_ids(user)
      reader = role!("reader")
      attrs = %{email: user.email, name: "New Name"}

      duplicate = %{attrs | email: other.email}

      assert {:error, changeset} =
               Auth.Accounts.update_user(user, duplicate, [reader.id], prior_roles)

      assert %{email: [_message]} = errors_on(changeset)
      assert user_role_ids(user) == prior_roles

      {:ok, _} = Auth.RBAC.assign_user_role(user, reader)
      assert {:error, changeset} = Auth.Accounts.update_user(user, attrs, [], prior_roles)
      assert %{role_ids: [_message]} = errors_on(changeset)
      assert Auth.Accounts.get_user(user.id).name == user.name
      assert user_role_ids(user) == [reader.id]

      assert {:ok, updated} = Auth.Accounts.update_user(user, attrs, [reader.id], [reader.id])
      assert updated.name == attrs.name
      assert {:error, :stale_user} = Auth.Accounts.update_user(user, attrs, [], [reader.id])
      assert user_role_ids(user) == [reader.id]
    end
  end

  describe "password credentials" do
    test "counts Unicode characters and preserves the bcrypt byte limit" do
      user = user!("alice@example.com")
      minimum = String.duplicate("🚀", 8)
      maximum = String.duplicate("🚀", 18)

      assert {:ok, %PasswordCredential{}} = Auth.Accounts.set_password(user, minimum)
      assert {:ok, %User{}} = Auth.Accounts.authenticate(user.email, minimum)

      assert {:ok, %PasswordCredential{}} = Auth.Accounts.set_password(user, maximum)
      assert {:ok, %User{}} = Auth.Accounts.authenticate(user.email, maximum)

      assert {:error, changeset} = Auth.Accounts.set_password(user, maximum <> "a")
      assert %{password: [_message]} = errors_on(changeset)

      assert {:error, :invalid_credentials} =
               Auth.Accounts.authenticate(user.email, maximum <> "a")

      assert {:ok, %User{}} = Auth.Accounts.authenticate(user.email, maximum)
    end

    test "stores a password hash and never plaintext" do
      user = user!("alice@example.com")

      assert {:ok, %PasswordCredential{} = credential} =
               Auth.Accounts.set_password(user, "correct horse battery staple")

      refute credential.password_hash == "correct horse battery staple"
      assert Bcrypt.verify_pass("correct horse battery staple", credential.password_hash)
    end

    test "authenticates with the correct password as the first factor only" do
      user = user!("alice@example.com")
      assert {:ok, _credential} = Auth.Accounts.set_password(user, "correct horse battery staple")

      assert {:ok, %User{} = authed} =
               Auth.Accounts.authenticate(" Alice@Example.COM ", "correct horse battery staple")

      assert authed.id == user.id
      assert is_nil(authed.last_login_at)
    end

    test "rejects a wrong password" do
      user = user!("alice@example.com")
      assert {:ok, _credential} = Auth.Accounts.set_password(user, "correct horse battery staple")

      assert {:error, :invalid_credentials} =
               Auth.Accounts.authenticate("alice@example.com", "wrong password")
    end

    test "rejects inactive users" do
      user = user!("alice@example.com")
      assert {:ok, _credential} = Auth.Accounts.set_password(user, "correct horse battery staple")
      assert {:ok, _user} = Auth.Accounts.disable_user(user)

      assert {:error, :inactive} =
               Auth.Accounts.authenticate("alice@example.com", "correct horse battery staple")
    end

    test "setting and replacing a password revokes sessions and rejects stale users" do
      user = user!("alice@example.com")
      initial_password = "correct horse battery staple"
      replacement_password = "11111111"
      {:ok, %{token: initial_session}} = Auth.Accounts.create_session(user)

      assert {:ok, %PasswordCredential{}} = Auth.Accounts.set_password(user, initial_password)
      assert {:error, :not_found} = Auth.Accounts.get_session_by_token(initial_session)

      {:ok, %{token: session}} = Auth.Accounts.create_session(user)
      assert {:error, changeset} = Auth.Accounts.set_password(user, nil)
      assert %{password: [_message]} = errors_on(changeset)
      assert {:ok, %Session{}} = Auth.Accounts.get_session_by_token(session)

      assert {:ok, %PasswordCredential{}} = Auth.Accounts.set_password(user, replacement_password)
      assert {:error, :not_found} = Auth.Accounts.get_session_by_token(session)

      assert {:error, :invalid_credentials} =
               Auth.Accounts.authenticate(user.email, initial_password)

      assert {:ok, %User{}} = Auth.Accounts.authenticate(user.email, replacement_password)

      assert {:error, :not_found} =
               Auth.Accounts.set_password(%User{id: Ecto.UUID.generate()}, replacement_password)
    end
  end

  describe "sessions" do
    test "creates, resolves, and revokes browser sessions without storing plaintext tokens" do
      user = user!("alice@example.com")

      assert {:ok, %{session: %Session{} = session, token: token}} =
               Auth.Accounts.create_session(user, %{
                 user_agent: "Mozilla/5.0",
                 ip: "203.0.113.9"
               })

      assert is_binary(token)
      refute session.token_hash == token
      assert session.user_id == user.id
      assert session.user_agent == "Mozilla/5.0"
      assert session.ip == "203.0.113.9"

      assert {:ok, %Session{id: session_id}} = Auth.Accounts.get_session_by_token(token)
      assert session_id == session.id

      assert {:ok, %Session{} = revoked} = Auth.Accounts.revoke_session(session)
      assert %DateTime{} = revoked.revoked_at

      assert {:error, :not_found} = Auth.Accounts.get_session_by_token(token)
    end

    test "lists sessions with users and revokes by id" do
      user = user!("alice@example.com")
      assert {:ok, %{session: session}} = Auth.Accounts.create_session(user)

      assert [%Session{id: session_id, user: %User{email: "alice@example.com"}}] =
               Auth.Accounts.list_sessions()

      assert session_id == session.id

      assert {:ok, %Session{revoked_at: %DateTime{}}} =
               Auth.Accounts.revoke_session_by_id(session.id)
    end

    test "disabling a user revokes active browser sessions" do
      user = user!("alice@example.com")
      assert {:ok, %{session: session, token: token}} = Auth.Accounts.create_session(user)

      assert {:ok, _resolved} = Auth.Accounts.get_session_by_token(token)
      assert {:ok, _disabled} = Auth.Accounts.disable_user(user)

      assert {:error, :not_found} = Auth.Accounts.get_session_by_token(token)
      assert %Session{revoked_at: %DateTime{}} = Backplane.Repo.get!(Session, session.id)
    end
  end

  describe "list_users/1" do
    test "returns users ordered by email" do
      charlie = user!("charlie@example.com")
      alice = user!("alice@example.com")
      bob = user!("bob@example.com")

      assert [^alice, ^bob, ^charlie] = Auth.Accounts.list_users()
    end
  end

  defp user!(email) do
    assert {:ok, user} = Auth.Accounts.create_user(%{email: email, name: email})
    user
  end

  defp role!(name) do
    assert {:ok, role} = Auth.RBAC.create_role(%{name: name})
    role
  end

  defp user_roles(user) do
    Repo.all(from a in UserRole, where: a.user_id == ^user.id, order_by: a.role_id)
  end

  defp user_role_ids(user), do: Enum.map(user_roles(user), & &1.role_id)

  defp challenge!(user, purpose, email) do
    token = Auth.Transactions.random()

    Repo.insert!(%Challenge{
      purpose: purpose,
      user_id: user.id,
      email: email,
      security_version: user.security_version,
      digest: Auth.Transactions.digest(token),
      expires_at: DateTime.add(DateTime.utc_now(), 300)
    })

    token
  end
end
