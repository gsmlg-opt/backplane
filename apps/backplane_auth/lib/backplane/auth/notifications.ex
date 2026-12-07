defmodule Backplane.Auth.Notifications do
  @moduledoc "Delivers one-time links from an encrypted outbox through Postmark or a local test mailbox."
  use Styx.Worker, queue: :default, max_attempts: 5
  import Ecto.Query
  alias Backplane.Auth.Lifecycle.Challenge
  alias Backplane.{HTTPClient, Repo, Settings}

  def proxy_binding_key, do: "auth.mail.postmark_outbound_proxy_id"

  def credential_names do
    Settings.Credentials.list()
    |> Enum.filter(&mail_credential?/1)
    |> Enum.map(& &1.name)
    |> Enum.sort()
  end

  defp mail_credential?(%{kind: "service", metadata: metadata}),
    do: (metadata || %{})["auth_type"] in [nil, "api_key"]

  defp mail_credential?(_), do: false

  def available? do
    case mode() do
      {:postmark, _, _} -> true
      {:mailbox, _} -> true
      _ -> false
    end
  end

  def recovery_used(%{email_verified_at: nil}), do: :ok

  def recovery_used(user) do
    notice = %Challenge{
      user_id: user.id,
      purpose: "recovery_notice",
      email: user.email,
      digest: :crypto.strong_rand_bytes(32),
      expires_at: DateTime.add(DateTime.utc_now(), 86_400),
      encrypted_message:
        Settings.Encryption.encrypt(
          "A recovery code was used to sign in to your Backplane account. Review your sessions and security settings."
        )
    }

    notice = Repo.insert!(notice)
    if available?(), do: enqueue(notice.id)
    :ok
  end

  def enqueue(id) do
    case mode() do
      {:mailbox, _pid} ->
        with :ok <- perform(%Styx.Job{args: %{"id" => id}}), do: {:ok, id}

      {:postmark, _, _} ->
        %{id: id} |> new() |> Styx.insert()

      _ ->
        {:error, :mail_unavailable}
    end
  end

  @impl true
  def perform(%Styx.Job{args: %{"id" => id}}) do
    Repo.transact(fn ->
      case Repo.one(
             from c in Challenge,
               where:
                 c.id == ^id and not is_nil(c.encrypted_message) and is_nil(c.used_at) and
                   c.expires_at > ^DateTime.utc_now(),
               lock: "FOR UPDATE"
           ) do
        nil ->
          {:ok, :done}

        challenge ->
          with {:ok, url} <- Settings.Encryption.decrypt(challenge.encrypted_message),
               :ok <- deliver(mode(), challenge, url) do
            Repo.update!(
              Ecto.Changeset.change(challenge,
                sent_at: DateTime.utc_now(),
                encrypted_message: nil
              )
            )

            {:ok, :done}
          else
            _ -> {:error, :delivery_failed}
          end
      end
    end)
    |> case do
      {:ok, :done} -> :ok
      error -> error
    end
  end

  def perform(%Styx.Job{}) do
    Backplane.Auth.Transactions.cleanup()
    Backplane.Auth.RateLimit.cleanup()
    Backplane.Auth.Federation.cleanup()
    now = DateTime.utc_now()

    pending =
      from c in Challenge,
        where:
          c.purpose == "recovery_notice" and not is_nil(c.encrypted_message) and
            c.expires_at > ^now,
        limit: 100,
        select: c.id

    if available?(), do: Enum.each(Repo.all(pending), &enqueue/1)

    expired = from c in Challenge, where: c.expires_at <= ^now, limit: 2000, select: c.id
    Repo.delete_all(from c in Challenge, where: c.id in subquery(expired))

    expired_factors =
      from f in Backplane.Auth.MFA.Factor,
        where: is_nil(f.confirmed_at) and f.expires_at <= ^now,
        limit: 2000,
        select: f.user_id

    Repo.delete_all(
      from f in Backplane.Auth.MFA.Factor,
        where:
          is_nil(f.confirmed_at) and f.expires_at <= ^now and
            f.user_id in subquery(expired_factors)
    )

    :ok
  end

  defp mode do
    mailbox = Application.get_env(:backplane_auth, :mailbox)

    cond do
      Application.get_env(:backplane, :env) in [:dev, :test] and is_pid(mailbox) ->
        {:mailbox, mailbox}

      true ->
        with from when is_binary(from) and from != "" <- Settings.get("auth.mail.from"),
             key when is_binary(key) and key != "" <-
               Settings.get("auth.mail.postmark_credential"),
             true <- mail_credential?(Settings.Credentials.Vault.get(key)),
             {:ok, secret} <- Settings.Credentials.fetch(key),
             do: {:postmark, from, secret}
    end
  end

  defp deliver({:mailbox, pid}, %{email: email}, url) do
    send(pid, {:backplane_account_mail, email, url})
    :ok
  end

  defp deliver({:postmark, from, key}, %{email: email, purpose: purpose}, message) do
    {subject, body} =
      if purpose == "recovery_notice" do
        {"Backplane recovery code used", message}
      else
        {"Backplane account confirmation",
         "Open this link to continue your Backplane account request.\n\n" <> message}
      end

    with {:ok, proxy} <- Backplane.OutboundProxies.resolve_binding(proxy_binding_key()),
         {:ok, %{status: 200, body: %{"ErrorCode" => 0}}} <-
           HTTPClient.post("https://api.postmarkapp.com/email",
             proxy: proxy,
             headers: [{"x-postmark-server-token", key}],
             json: %{
               From: from,
               To: email,
               Subject: subject,
               TextBody: body
             },
             redirect: false,
             retry: false,
             receive_timeout: 8_000
           ) do
      :ok
    else
      _ -> {:error, :delivery_failed}
    end
  end

  defp deliver(_, _, _), do: {:error, :mail_unavailable}
end
