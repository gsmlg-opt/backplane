defmodule Backplane.Auth.NotificationsProxyTest do
  use Backplane.Auth.DataCase, async: false

  alias Backplane.Auth.Lifecycle.Challenge
  alias Backplane.Auth.Notifications
  alias Backplane.{OutboundProxies, Settings}

  test "Postmark tunnels through its selected proxy and retains the message for retry on failure" do
    keys = ["auth.mail.from", "auth.mail.postmark_credential"]
    previous = Enum.map(keys, &{&1, Settings.get(&1)})
    mailbox = Application.get_env(:backplane_auth, :mailbox)
    Application.delete_env(:backplane_auth, :mailbox)
    {:ok, credential} = Settings.Credentials.store("mail-proxy-test", "fake-key", "service")

    on_exit(fn ->
      :ets.insert(:backplane_settings, previous)
      Settings.Credentials.Vault.remove(credential.name)
      if mailbox, do: Application.put_env(:backplane_auth, :mailbox, mailbox)
    end)

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    proxy = Repo.insert!(%OutboundProxies{name: "postmark", url: "http://127.0.0.1:#{port}"})

    :ok =
      Settings.set_with_proxy_bindings(Enum.zip(keys, ["from@example.test", credential.name]), %{
        Notifications.proxy_binding_key() => proxy.id
      })

    challenge =
      Repo.insert!(%Challenge{
        purpose: "invite",
        email: "recipient@example.test",
        digest: :crypto.strong_rand_bytes(32),
        expires_at: DateTime.add(DateTime.utc_now(), 120),
        encrypted_message: Settings.Encryption.encrypt("test message")
      })

    request =
      Task.async(fn -> Notifications.perform(%Styx.Job{args: %{"id" => challenge.id}}) end)

    assert {:ok, socket} = :gen_tcp.accept(listener, 5_000)
    assert {:ok, "CONNECT api.postmarkapp.com:443 " <> _} = :gen_tcp.recv(socket, 0, 5_000)
    :gen_tcp.close(socket)
    assert {:error, :delivery_failed} = Task.await(request)
    assert Repo.get!(Challenge, challenge.id).encrypted_message == challenge.encrypted_message
  end
end
