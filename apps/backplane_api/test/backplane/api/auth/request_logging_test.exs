defmodule Backplane.Api.Auth.RequestLoggingTest do
  use Backplane.Api.ConnCase, async: false

  import ExUnit.CaptureLog

  alias Backplane.Auth.{Accounts, Lifecycle, MFA}
  alias Backplane.Observability.RuntimeSink
  alias Backplane.Repo
  alias Backplane.Settings.Encryption

  @password "synthetic-password-for-logging-check-934"
  @totp_seed "12345678901234567890"

  @tag :tmp_dir
  test "public auth requests redact form credentials and challenge URLs", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    configure_capture()
    log_file = Path.join(tmp_dir, "observability.jsonl")

    start_supervised!(
      {RuntimeSink, log_to_logger: false, log_to_console: false, log_to_file: log_file}
    )

    {:ok, user} = Accounts.create_user(%{email: "logging-fixture@example.test"})
    {:ok, _credential} = Accounts.set_password(user, @password)

    Repo.insert!(%MFA.Factor{
      user_id: user.id,
      secret: Encryption.encrypt(@totp_seed),
      confirmed_at: DateTime.utc_now(),
      last_step: 0
    })

    code = MFA.totp(@totp_seed, div(System.system_time(:second), 30))
    invitation_path = invitation_path()
    link_token = Path.basename(invitation_path)

    log =
      capture_log(fn ->
        assert %{status: :ok} = RuntimeSink.health()

        :telemetry.execute([:backplane, :mcp_request, :start], %{}, %{
          method: "logging-fixture-control"
        })

        assert %{accepted: accepted} = RuntimeSink.health()
        assert accepted > 0

        page = get(conn, "/login")

        first_factor =
          submit(page, "/login", "#login-form", %{"email" => user.email, "password" => @password})

        challenge_path = redirected_to(first_factor, 303)
        assert URI.parse(challenge_path).path == "/login/mfa"
        challenge_query = challenge_path |> URI.parse() |> Map.fetch!(:query)

        send(
          self(),
          {:logging_fixture_transaction, URI.decode_query(challenge_query)["transaction"]}
        )

        challenge = get(recycle(first_factor), challenge_path)
        signed_in = submit(challenge, "/login/mfa", "#mfa-form", %{"code" => code})
        assert redirected_to(signed_in, 303) == "/account"

        assert recycle(conn) |> get(invitation_path) |> html_response(200) =~
                 "Accept your invitation"

        assert recycle(conn) |> put(invitation_path) |> response(404)

        for prefix <- ["/email/verify", "/password/reset", "/login/resume"] do
          assert recycle(conn) |> get("#{prefix}/#{link_token}") |> response(400)
        end
      end)

    assert log =~ "Backplane.Api.Auth.LoginController.create"
    assert log =~ "Backplane.Api.Auth.LoginController.verify_mfa"
    assert log =~ "Backplane.Api.Auth.LifecycleController.new_invitation"
    assert log =~ "[FILTERED]"
    assert File.read!(log_file) =~ "logging-fixture-control"

    refute String.contains?(log, @password), "request log contained the password fixture"
    refute String.contains?(log, inspect(code)), "request log contained the OTP fixture"
    refute String.contains?(log, link_token), "request log contained a challenge link token"
    assert_receive {:logging_fixture_transaction, transaction} when is_binary(transaction)
    refute String.contains?(log, transaction), "request log contained an MFA redirect handle"

    sink_log = File.read!(log_file)

    refute String.contains?(sink_log, [@password, inspect(code), link_token, transaction]),
           "RuntimeSink output contained a request credential fixture"
  end

  defp configure_capture do
    previous_level = Logger.level()
    previous_mailbox = Application.get_env(:backplane_auth, :mailbox)

    Logger.configure(level: :debug)
    Application.put_env(:backplane_auth, :mailbox, self())

    on_exit(fn ->
      Logger.configure(level: previous_level)

      if previous_mailbox do
        Application.put_env(:backplane_auth, :mailbox, previous_mailbox)
      else
        Application.delete_env(:backplane_auth, :mailbox)
      end
    end)
  end

  defp invitation_path do
    recipient = "logging-invitation@example.test"
    assert {:ok, :queued} = Lifecycle.invite(recipient)
    assert_receive {:backplane_account_mail, ^recipient, link}
    URI.parse(link).path
  end

  defp submit(page, path, selector, fields) do
    hidden =
      page
      |> html_response(200)
      |> Floki.parse_document!()
      |> Floki.find(selector <> " input[type=hidden]")
      |> Map.new(fn input ->
        {[name], [value]} = {Floki.attribute(input, "name"), Floki.attribute(input, "value")}
        {name, value}
      end)

    page
    |> recycle()
    |> put_private(:plug_skip_csrf_protection, false)
    |> post(path, Map.merge(hidden, fields))
  end
end
