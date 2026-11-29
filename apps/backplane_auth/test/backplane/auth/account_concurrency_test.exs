defmodule Backplane.Auth.AccountConcurrencyTest do
  use ExUnit.Case, async: false

  import Backplane.Auth.Fixtures
  import Ecto.Query

  alias Backplane.Accounts, as: ProviderConfig

  alias Backplane.Auth.{Accounts, Authentication, Federation, Lifecycle, MFA, Transactions}
  alias Backplane.Auth.Schemas.{AuditEvent, FederationAttempt, Session, User}
  alias Backplane.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @password "correct horse battery staple"

  test "concurrent uses of the same TOTP step create one session and reject drift outside the window" do
    [user] = create_users(1)
    {secret, _codes} = unboxed(fn -> enroll_totp(user) end)

    {first, second, obsolete} =
      unboxed(fn ->
        {prepare_mfa(user), prepare_mfa(user), prepare_mfa(user)}
      end)

    step = current_step()
    outside = outside_window_code(secret, step)
    assert {:error, :invalid_code} = unboxed(fn -> verify_mfa(user, obsolete, outside) end)
    code = MFA.totp(secret, step)

    assert {{:ok, %{session: %{amr: ["pwd", "otp"]}}}, {:error, :invalid_code}} =
             race(fn -> verify_mfa(user, first, code) end, fn ->
               verify_mfa(user, second, code)
             end)

    unboxed(fn ->
      assert Repo.get!(MFA.Factor, user.id).last_step == step
      assert active_sessions(user) == 1
    end)
  end

  test "concurrent recovery code submission consumes the code once for independent logins" do
    [user] = create_users(1)

    {code, first, second} =
      unboxed(fn ->
        {_secret, [code | _]} = enroll_totp(user)
        {code, prepare_mfa(user), prepare_mfa(user)}
      end)

    assert {{:ok, %{session: %{amr: ["pwd", "recovery_code"]}}}, {:error, :invalid_code}} =
             race(fn -> verify_mfa(user, first, code) end, fn ->
               verify_mfa(user, second, code)
             end)

    unboxed(fn ->
      assert active_sessions(user) == 1

      assert Repo.get_by!(MFA.RecoveryCode, user_id: user.id, digest: Transactions.digest(code)).used_at
    end)
  end

  test "email challenge preview leaves it usable and concurrent verification consumes it once" do
    [user] = create_users(1)
    email = user.email
    previous_mailbox = Application.fetch_env(:backplane_auth, :mailbox)
    Application.put_env(:backplane_auth, :mailbox, self())

    on_exit(fn ->
      case previous_mailbox do
        {:ok, mailbox} -> Application.put_env(:backplane_auth, :mailbox, mailbox)
        :error -> Application.delete_env(:backplane_auth, :mailbox)
      end
    end)

    assert {:ok, :queued} = unboxed(fn -> Lifecycle.resend(Accounts.get_user(user.id)) end)
    assert_receive {:backplane_account_mail, ^email, url}
    token = url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()

    unboxed(fn ->
      assert Lifecycle.valid_challenge?("verify", token)
      assert Lifecycle.valid_challenge?("verify", token)
      refute Accounts.get_user(user.id).email_verified_at
    end)

    assert {{:ok, verified}, {:error, :invalid_challenge}} =
             race(fn -> Lifecycle.verify_email(token) end, fn -> Lifecycle.verify_email(token) end)

    unboxed(fn ->
      assert Accounts.get_user(user.id).email_verified_at == verified.email_verified_at
      refute Lifecycle.valid_challenge?("verify", token)
      assert Repo.get_by!(Lifecycle.Challenge, digest: Transactions.digest(token)).used_at
    end)
  end

  test "federation cleanup bounds each pass and preserves unexpired attempts" do
    :ok = Sandbox.checkout(Repo)
    now = DateTime.utc_now()

    {:ok, provider} =
      ProviderConfig.create_auth_provider(%{
        slug: "cleanup-#{Ecto.UUID.generate()}",
        name: "Cleanup test",
        kind: "oidc",
        client_id: Ecto.UUID.generate(),
        client_secret: "synthetic-cleanup-secret"
      })

    expired_at = ~U[2000-01-01 00:00:00.000000Z]
    current_id = Ecto.UUID.generate()

    new_attempt = fn id, expires_at ->
      %{
        id: id,
        provider_id: provider.id,
        provider_revision: provider.updated_at,
        state_digest: Transactions.digest(id),
        browser_binding: Transactions.digest(id),
        nonce: "fixture-nonce",
        payload: "fixture-payload",
        purpose: "login",
        stage: "pending",
        expires_at: expires_at
      }
    end

    expired = for _ <- 1..2_001, do: new_attempt.(Ecto.UUID.generate(), expired_at)
    current = new_attempt.(current_id, DateTime.add(now, 600))
    Repo.insert_all(FederationAttempt, [current | expired])

    assert {2_000, _} = Federation.cleanup()

    assert Repo.aggregate(
             from(a in FederationAttempt, where: a.provider_id == ^provider.id),
             :count
           ) == 2

    assert {1, _} = Federation.cleanup()
    assert Repo.get!(FederationAttempt, current_id).expires_at == current.expires_at
  end

  defp race(first_operation, second_operation) do
    test = self()

    first =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            pid = backend_pid()
            result = first_operation.()
            send(test, {:holding_transaction, pid})

            receive do
              :commit -> result
            after
              5_000 -> Repo.rollback(:test_race_timeout)
            end
          end)
        end)
      end)

    assert_receive {:holding_transaction, first_pid}, 5_000

    second =
      Task.async(fn ->
        unboxed(fn ->
          send(test, {:competing_transaction, backend_pid()})
          second_operation.()
        end)
      end)

    assert_receive {:competing_transaction, second_pid}, 5_000
    refute first_pid == second_pid
    assert unboxed(fn -> waits_for?(second_pid, first_pid, 100) end)
    send(first.pid, :commit)

    assert {:ok, first_result} = Task.await(first)
    {first_result, Task.await(second)}
  end

  defp waits_for?(_waiting, _blocking, 0), do: false

  defp waits_for?(waiting, blocking, remaining) do
    case Repo.query!("SELECT $1::integer = ANY(pg_blocking_pids($2::integer))", [
           blocking,
           waiting
         ]).rows do
      [[true]] ->
        true

      [[false]] ->
        Process.sleep(10)
        waits_for?(waiting, blocking, remaining - 1)
    end
  end

  defp backend_pid do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  defp create_users(count) do
    {:ok, users} =
      unboxed(fn ->
        Repo.transaction(fn -> Enum.map(1..count, fn _ -> auth_user_fixture!() end) end)
      end)

    on_exit(fn ->
      unboxed(fn ->
        ids = Enum.map(users, & &1.id)

        Repo.delete_all(from e in AuditEvent, where: e.actor_id in ^ids or e.target_id in ^ids)
        Repo.delete_all(from u in User, where: u.id in ^ids)

        buckets =
          for user <- users,
              {kind, key} <- [
                {"source", user.id},
                {"account", user.email},
                {"mfa", user.id},
                {"enrollment", user.id},
                {"mail:verify", user.email}
              ] do
            :crypto.hash(:sha256, [kind, 0, key])
          end

        Repo.query!("DELETE FROM auth_rate_windows WHERE bucket = ANY($1::bytea[])", [buckets],
          log: false
        )
      end)
    end)

    users
  end

  defp enroll_totp(user) do
    binding = Transactions.random()
    {:ok, login} = Authentication.start_login(binding, nil)

    assert {:ok, %{session: session}} =
             Authentication.password(login, binding, user.email, @password, %{ip: user.id})

    {:ok, setup} = MFA.enroll(user, session)
    secret = Base.decode32!(setup, padding: false)
    {:ok, codes} = MFA.confirm(user, session, MFA.totp(secret, current_step() - 1))
    {secret, codes}
  end

  defp prepare_mfa(user) do
    binding = Transactions.random()
    {:ok, login} = Authentication.start_login(binding, nil)

    assert {:mfa_required, handle} =
             Authentication.password(login, binding, user.email, @password, %{ip: user.id})

    {handle, binding}
  end

  defp verify_mfa(user, {handle, binding}, code) do
    Authentication.mfa(handle, binding, code, %{ip: user.id})
  end

  defp active_sessions(user) do
    Repo.aggregate(
      from(s in Session, where: s.user_id == ^user.id and is_nil(s.revoked_at)),
      :count
    )
  end

  defp current_step, do: div(System.system_time(:second), 30)

  defp outside_window_code(secret, step) do
    nearby = MapSet.new((step - 1)..(step + 2), &MFA.totp(secret, &1))

    Enum.find_value((step - 10)..(step - 4), fn old_step ->
      code = MFA.totp(secret, old_step)
      if !MapSet.member?(nearby, code), do: code
    end)
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
