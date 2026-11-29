defmodule Backplane.Api.Auth.LifecycleController do
  use Backplane.Api, :controller

  alias Backplane.Auth.{Lifecycle, Notifications}

  def new_registration(conn, _params) do
    cond do
      not Lifecycle.registration_open?() ->
        message(
          conn,
          dgettext("common", "Account registration"),
          dgettext(
            "common",
            "Ask a Backplane administrator for an invitation to create an account."
          )
        )

      not Notifications.available?() ->
        mail_unavailable(conn)

      true ->
        credentials(conn, :registration, ~p"/register")
    end
  end

  def register(conn, %{"email" => email, "name" => name, "password" => password})
      when is_binary(email) and is_binary(name) and is_binary(password) do
    case Lifecycle.register(email, name, password) do
      {:ok, _user} ->
        message(
          conn,
          dgettext("common", "Check your email"),
          dgettext(
            "common",
            "Use the verification link sent to your email to finish setting up your account."
          )
        )

      {:error, :mail_unavailable} ->
        mail_unavailable(conn)

      {:error, :registration_unavailable} ->
        new_registration(conn, %{})

      {:error, _reason} ->
        conn
        |> put_status(:unprocessable_entity)
        |> credentials(:registration, ~p"/register", email, name, validation_error())
    end
  end

  def register(conn, _params), do: conn |> put_status(:bad_request) |> new_registration(%{})

  def new_invitation(conn, %{"token" => token}) do
    if Lifecycle.valid_challenge?("invite", token) do
      credentials(conn, :invitation, ~p"/invitations/#{token}")
    else
      invalid_link(conn)
    end
  end

  def accept_invitation(conn, %{"token" => token, "name" => name, "password" => password})
      when is_binary(name) and is_binary(password) do
    case Lifecycle.accept_invitation(token, name, password) do
      {:ok, _user} ->
        message(
          conn,
          dgettext("common", "Account created"),
          dgettext("common", "You can now sign in with your email and password.")
        )

      {:error, _reason} ->
        if Lifecycle.valid_challenge?("invite", token) do
          conn
          |> put_status(:unprocessable_entity)
          |> credentials(:invitation, ~p"/invitations/#{token}", nil, name, validation_error())
        else
          invalid_link(conn)
        end
    end
  end

  def accept_invitation(conn, params),
    do: conn |> put_status(:bad_request) |> new_invitation(params)

  def confirm_email(conn, %{"token" => token}) do
    if Lifecycle.valid_challenge?("verify", token) do
      page(conn, :verify, dgettext("common", "Verify your email"),
        action: ~p"/email/verify/#{token}"
      )
    else
      invalid_link(conn)
    end
  end

  def verify_email(conn, %{"token" => token}) do
    case Lifecycle.verify_email(token) do
      {:ok, _user} ->
        message(
          conn,
          dgettext("common", "Email verified"),
          dgettext("common", "Your email address has been verified.")
        )

      {:error, _reason} ->
        invalid_link(conn)
    end
  end

  def new_recovery(conn, _params) do
    if Notifications.available?() do
      page(conn, :forgot, dgettext("common", "Recover your account"), error: nil)
    else
      mail_unavailable(conn)
    end
  end

  def send_recovery(conn, %{"email" => email}) when is_binary(email) do
    case Lifecycle.forgot(email) do
      :ok ->
        message(
          conn,
          dgettext("common", "Check your email"),
          dgettext(
            "common",
            "If recovery is available for that address, you will receive a password reset link."
          )
        )

      {:error, :mail_unavailable} ->
        mail_unavailable(conn)
    end
  end

  def send_recovery(conn, _params), do: conn |> put_status(:bad_request) |> new_recovery(%{})

  def new_reset(conn, %{"token" => token}) do
    if Lifecycle.valid_challenge?("reset", token) do
      credentials(conn, :reset, ~p"/password/reset/#{token}")
    else
      invalid_link(conn)
    end
  end

  def reset(conn, %{"token" => token, "password" => password}) when is_binary(password) do
    case Lifecycle.reset(token, password) do
      {:ok, _user} ->
        message(
          conn,
          dgettext("common", "Password updated"),
          dgettext("common", "Sign in with your new password.")
        )

      {:error, _reason} ->
        if Lifecycle.valid_challenge?("reset", token) do
          conn
          |> put_status(:unprocessable_entity)
          |> credentials(:reset, ~p"/password/reset/#{token}", nil, nil, validation_error())
        else
          invalid_link(conn)
        end
    end
  end

  def reset(conn, params), do: conn |> put_status(:bad_request) |> new_reset(params)

  defp credentials(conn, mode, action, email \\ nil, name \\ nil, error \\ nil) do
    title =
      case mode do
        :registration -> dgettext("common", "Create an account")
        :invitation -> dgettext("common", "Accept your invitation")
        :reset -> dgettext("common", "Set a new password")
      end

    page(conn, :credentials, title,
      mode: mode,
      action: action,
      email: email,
      name: name,
      error: error
    )
  end

  defp validation_error do
    dgettext(
      "errors",
      "Your details could not be saved. Check the form and use a password of at least 8 characters."
    )
  end

  defp invalid_link(conn) do
    conn
    |> put_status(:bad_request)
    |> message(
      dgettext("common", "Link unavailable"),
      dgettext(
        "errors",
        "This link has expired or has already been used. Request a new link to continue."
      )
    )
  end

  defp mail_unavailable(conn) do
    conn
    |> put_status(:service_unavailable)
    |> message(
      dgettext("common", "Email unavailable"),
      dgettext(
        "errors",
        "Backplane cannot send email right now. Contact your administrator for help."
      )
    )
  end

  defp message(conn, title, body), do: page(conn, :message, title, message: body)

  defp page(conn, template, title, assigns) do
    conn
    |> put_layout(html: false)
    |> render(template, [page_title: title] ++ assigns)
  end
end
