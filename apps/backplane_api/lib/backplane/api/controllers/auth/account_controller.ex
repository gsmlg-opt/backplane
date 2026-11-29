defmodule Backplane.Api.Auth.AccountController do
  use Backplane.Api, :controller

  alias Backplane.Api.Auth.BrowserSession

  alias Backplane.Auth.{
    Accounts,
    Authentication,
    Federation,
    Grants,
    Identities,
    Lifecycle,
    MFA,
    Notifications
  }

  plug :require_account

  plug :require_recent
       when action in [
              :revoke_grant,
              :revoke_all_grants,
              :change_email,
              :change_password,
              :enroll_totp,
              :confirm_totp,
              :cancel_totp,
              :disable_totp,
              :regenerate_codes
            ]

  def show(conn, _params), do: account_page(conn, :overview, dgettext("common", "My account"))

  def profile(conn, _params) do
    render_profile(conn, conn.assigns.current_user.name)
  end

  def update_profile(conn, %{"name" => name}) when is_binary(name) do
    case Accounts.update_profile(conn.assigns.current_user, %{name: name}) do
      {:ok, _user} ->
        conn
        |> put_flash(:info, dgettext("common", "Profile saved."))
        |> see_other(~p"/account/profile")

      {:error, _error} ->
        conn
        |> put_status(:unprocessable_entity)
        |> render_profile(
          name,
          dgettext("errors", "The display name could not be saved. Check the name and try again.")
        )
    end
  end

  def update_profile(conn, _params), do: conn |> put_status(:bad_request) |> profile(%{})

  def resend_verification(conn, _params) do
    case Lifecycle.resend(conn.assigns.current_user) do
      {:ok, _verification} ->
        conn
        |> put_flash(:info, dgettext("common", "Check your email for a verification link."))
        |> see_other(~p"/account/profile")

      {:error, reason} ->
        email_error(conn, reason)
    end
  end

  def change_email(conn, %{"email" => email}) when is_binary(email) do
    case Lifecycle.change_email(conn.assigns.current_user, conn.assigns.current_session, email) do
      {:ok, _verification} ->
        conn
        |> put_flash(
          :info,
          dgettext(
            "common",
            "Confirm your new email address using the link sent to it. You can keep signing in with your current email until then."
          )
        )
        |> see_other(~p"/account/profile")

      {:error, reason} ->
        email_error(conn, reason)
    end
  end

  def change_email(conn, _params), do: email_error(conn, :invalid_email)

  def change_password(conn, %{"password" => password}) when is_binary(password) do
    case Lifecycle.change_password(
           conn.assigns.current_user,
           conn.assigns.current_session,
           password
         ) do
      {:ok, %{token: token}} ->
        conn
        |> BrowserSession.establish(token)
        |> put_flash(:info, dgettext("common", "Password updated."))
        |> see_other(~p"/account/security")

      {:ok, _credential} ->
        conn
        |> clear_session()
        |> configure_session(renew: true)
        |> put_flash(
          :info,
          dgettext("common", "Password updated. Sign in with your new password.")
        )
        |> see_other(~p"/login")

      {:error, :reauthenticate} ->
        redirect_reauth(conn, ~p"/account/security")

      {:error, _reason} ->
        password_error(conn)
    end
  end

  def change_password(conn, _params), do: password_error(conn)

  def security(conn, _params), do: render_security(conn)

  def enroll_totp(conn, _params) do
    case MFA.enroll(conn.assigns.current_user, conn.assigns.current_session) do
      {:ok, _secret} -> see_other(conn, ~p"/account/security")
      {:error, reason} -> security_error(conn, reason)
    end
  end

  def confirm_totp(conn, %{"code" => code}) when is_binary(code) do
    case MFA.confirm(conn.assigns.current_user, conn.assigns.current_session, code) do
      {:ok, codes} ->
        conn
        |> configure_session(drop: true)
        |> render_recovery_codes(codes, ~p"/login")

      {:error, reason} ->
        security_error(conn, reason)
    end
  end

  def confirm_totp(conn, _params), do: security_error(conn, :invalid_code)

  def cancel_totp(conn, _params) do
    case MFA.cancel(conn.assigns.current_user, conn.assigns.current_session) do
      {:ok, _done} -> see_other(conn, ~p"/account/security")
      {:error, reason} -> security_error(conn, reason)
    end
  end

  def disable_totp(conn, _params) do
    case MFA.disable(conn.assigns.current_user, conn.assigns.current_session) do
      {:ok, _done} ->
        conn
        |> clear_session()
        |> configure_session(renew: true)
        |> put_flash(
          :info,
          dgettext("common", "Two-factor authentication was disabled. Sign in again.")
        )
        |> see_other(~p"/login")

      {:error, reason} ->
        security_error(conn, reason)
    end
  end

  def regenerate_codes(conn, _params) do
    case MFA.regenerate(conn.assigns.current_user, conn.assigns.current_session) do
      {:ok, codes} -> render_recovery_codes(conn, codes, ~p"/account/security")
      {:error, reason} -> security_error(conn, reason)
    end
  end

  def identities(conn, _params) do
    conn
    |> assign(:identities, Identities.list(conn.assigns.current_user))
    |> assign(:providers, Federation.providers())
    |> account_page(:identities, dgettext("common", "Sign-in methods"))
  end

  def sessions(conn, _params) do
    conn
    |> assign(:sessions, Accounts.list_sessions(conn.assigns.current_user))
    |> account_page(:sessions, dgettext("common", "Sessions"))
  end

  def revoke_session(conn, %{"id" => id}) do
    case Accounts.revoke_owned_session(conn.assigns.current_user, id) do
      {:ok, _revoked} when id == conn.assigns.current_session.id ->
        signed_out(conn)

      {:ok, _revoked} ->
        conn
        |> put_flash(:info, dgettext("common", "Session revoked."))
        |> see_other(~p"/account/sessions")

      {:error, _reason} ->
        conn
        |> put_status(:not_found)
        |> put_flash(:error, dgettext("errors", "Session is unavailable."))
        |> sessions(%{})
    end
  end

  def revoke_other_sessions(conn, _params) do
    {:ok, _count} =
      Accounts.revoke_other_sessions(conn.assigns.current_user, conn.assigns.current_session.id)

    conn
    |> put_flash(:info, dgettext("common", "Other sessions revoked."))
    |> see_other(~p"/account/sessions")
  end

  def revoke_all_sessions(conn, _params) do
    {:ok, _count} = Accounts.revoke_other_sessions(conn.assigns.current_user, nil)
    signed_out(conn)
  end

  def applications(conn, _params) do
    conn
    |> assign(:grants, Grants.list(conn.assigns.current_user))
    |> account_page(:applications, dgettext("common", "Applications"))
  end

  def revoke_all_grants(conn, _params) do
    {:ok, _count} = Grants.revoke_all(conn.assigns.current_user)

    conn
    |> put_flash(:info, dgettext("common", "Access revoked for all applications."))
    |> see_other(~p"/account/applications")
  end

  def revoke_grant(conn, %{"id" => id}) do
    case Grants.revoke(conn.assigns.current_user, id) do
      {:ok, _grant} ->
        conn
        |> put_flash(:info, dgettext("common", "Application access revoked."))
        |> see_other(~p"/account/applications")

      {:error, _reason} ->
        conn
        |> put_status(:not_found)
        |> put_flash(:error, dgettext("errors", "Application authorization is unavailable."))
        |> applications(%{})
    end
  end

  defp require_account(conn, _opts) do
    case BrowserSession.current(conn) do
      {:ok, session, user} ->
        conn
        |> assign(:current_session, session)
        |> assign(:current_user, user)

      {:error, :login_required} ->
        conn
        |> see_other(~p"/login")
        |> halt()
    end
  end

  defp require_recent(conn, _opts) do
    if Authentication.recent_for?(conn.assigns.current_user, conn.assigns.current_session) do
      conn
    else
      redirect_reauth(conn, recent_return_path(conn))
    end
  end

  defp recent_return_path(%{private: %{phoenix_action: action}})
       when action in [:revoke_grant, :revoke_all_grants],
       do: ~p"/account/applications"

  defp recent_return_path(%{private: %{phoenix_action: :change_email}}), do: ~p"/account/profile"
  defp recent_return_path(_conn), do: ~p"/account/security"

  defp redirect_reauth(conn, path) do
    conn
    |> put_flash(:info, dgettext("common", "Confirm your identity, then try the action again."))
    |> see_other(~p"/reauthenticate?#{%{return_to: path}}")
    |> halt()
  end

  defp render_profile(conn, name, name_error \\ nil) do
    conn
    |> assign(:name, name)
    |> assign(:name_error, name_error)
    |> assign(:mail_available, Notifications.available?())
    |> account_page(:profile, dgettext("common", "Profile"))
  end

  defp email_error(conn, :reauthenticate), do: redirect_reauth(conn, ~p"/account/profile")

  defp email_error(conn, _reason) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_flash(
      :error,
      dgettext(
        "errors",
        "The verification link could not be sent. Check the address and try again."
      )
    )
    |> profile(%{})
  end

  defp password_error(conn) do
    conn
    |> put_status(:unprocessable_entity)
    |> render_security(
      password_error:
        dgettext(
          "errors",
          "The password could not be saved. Use a password of at least 8 characters and verify your email before adding a password."
        )
    )
  end

  defp render_security(conn, errors \\ []) do
    user = conn.assigns.current_user

    secret =
      case MFA.pending(user, conn.assigns.current_session) do
        {:ok, secret} -> secret
        {:error, _reason} -> nil
      end

    conn
    |> assign(:totp_enabled, MFA.enabled?(user.id))
    |> assign(:secret, secret)
    |> assign(:code_error, errors[:code_error])
    |> assign(:password_error, errors[:password_error])
    |> account_page(:security, dgettext("common", "Security"))
  end

  defp security_error(conn, :reauthenticate), do: redirect_reauth(conn, ~p"/account/security")

  defp security_error(conn, :enrollment_in_progress) do
    conn
    |> put_status(:conflict)
    |> put_flash(
      :error,
      dgettext(
        "errors",
        "Authenticator setup is already open elsewhere. Finish or cancel that setup, or try again after it expires."
      )
    )
    |> render_security()
  end

  defp security_error(conn, :invalid_code) do
    conn
    |> put_status(:unprocessable_entity)
    |> render_security(
      code_error:
        dgettext(
          "errors",
          "That code is invalid or expired. Check the code or start setup again."
        )
    )
  end

  defp security_error(conn, _reason) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_flash(
      :error,
      dgettext("errors", "The security change could not be completed. Try again.")
    )
    |> render_security()
  end

  defp render_recovery_codes(conn, codes, path) do
    conn
    |> put_view(html: Backplane.Api.Auth.LoginHTML)
    |> assign(:codes, codes)
    |> assign(:continue_to, path)
    |> account_page(:recovery_codes, dgettext("common", "Recovery codes"))
  end

  defp signed_out(conn) do
    conn
    |> configure_session(drop: true)
    |> see_other(~p"/login")
  end

  defp see_other(conn, path), do: conn |> put_status(:see_other) |> redirect(to: path)

  defp account_page(conn, template, title) do
    conn
    |> put_layout(html: false)
    |> render(template, page_title: title)
  end
end
