defmodule Backplane.Api.Auth.FederationController do
  use Backplane.Api, :controller

  alias Backplane.Api.Auth.{BrowserBinding, BrowserSession, LoginController, LoginHTML}
  alias Backplane.Auth.{Federation, RateLimit}

  def start(conn, %{"provider" => slug} = params) do
    {conn, binding} = BrowserBinding.ensure(conn)

    result =
      with :ok <- limit(conn, "federation.start", 60) do
        case params do
          %{"purpose" => "link"} ->
            with {:ok, session, user} <- BrowserSession.current(conn),
                 do: Federation.start_link(slug, binding, session, user)

          %{"login_transaction" => token} ->
            Federation.start(slug, binding, token)

          _ ->
            {:error, :invalid_transaction}
        end
      end

    case result do
      {:ok, url} -> conn |> put_status(:see_other) |> redirect(external: url)
      {:error, :reauthentication_required} -> reauthenticate(conn)
      {:error, :login_required} -> redirect(conn, to: ~p"/login")
      {:error, reason} -> failure(conn, reason)
    end
  end

  def callback(conn, %{"provider" => slug} = params) when slug in ["github", "google"] do
    finish_callback(conn, slug, params, get_session(conn, :auth_browser_binding))
  end

  def callback(conn, _params), do: failure(conn, :invalid_callback)

  def apple_callback(conn, _params) do
    with [type | _] <- get_req_header(conn, "content-type"),
         {:ok, "application", "x-www-form-urlencoded", _params} <-
           Plug.Conn.Utils.content_type(type) do
      finish_callback(conn, "apple", conn.body_params, nil)
    else
      _ -> failure(conn, :invalid_callback)
    end
  end

  defp finish_callback(conn, slug, params, binding) do
    with :ok <- limit(conn, "federation.callback", 100),
         {:ok, handle} <- Federation.callback(slug, params, binding) do
      conn |> put_status(:see_other) |> redirect(to: ~p"/login/resume/#{handle}")
    else
      {:error, reason} -> failure(conn, reason)
    end
  end

  def resume(conn, %{"continuation" => handle}) do
    binding = get_session(conn, :auth_browser_binding)

    session =
      case BrowserSession.current(conn) do
        {:ok, session, _user} -> session
        _ -> nil
      end

    case Federation.resume(handle, binding, session, BrowserSession.attrs(conn)) do
      :linked ->
        conn
        |> put_flash(:info, dgettext("common", "Sign-in method linked."))
        |> put_status(:see_other)
        |> redirect(to: ~p"/account/identities")

      {:link_error, _error} ->
        conn
        |> put_flash(:error, dgettext("errors", "That sign-in method could not be linked."))
        |> put_status(:see_other)
        |> redirect(to: ~p"/account/identities")

      {:onboarding, handle} ->
        conn
        |> put_status(:see_other)
        |> redirect(to: ~p"/login/onboarding?#{%{attempt: handle}}")

      {:error, reason} ->
        failure(conn, reason)

      result ->
        complete(conn, result)
    end
  end

  def onboarding(conn, %{"attempt" => handle} = params) do
    render_onboarding(conn, handle, params["verification"])
  end

  def onboarding(conn, _params), do: failure(conn, :invalid_callback)

  def submit_onboarding(conn, %{"attempt" => handle, "email" => email, "submit" => "send"}) do
    with :ok <- limit(conn, "federation.onboarding.email", 15),
         {:ok, :queued} <-
           Federation.send_onboarding_email(
             handle,
             get_session(conn, :auth_browser_binding),
             email
           ) do
      message = dgettext("common", "Check your inbox to continue account setup.")
      render_onboarding(conn, handle, nil, info: message)
    else
      {:error, :rate_limited} ->
        failure(conn, :rate_limited)

      _ ->
        render_onboarding(conn, handle, nil,
          error: dgettext("errors", "Verification email could not be sent.")
        )
    end
  end

  def submit_onboarding(conn, %{"attempt" => handle} = params) do
    data = BrowserSession.attrs(conn)

    result =
      with :ok <- limit(conn, "federation.onboarding", 30) do
        Federation.finish_onboarding(
          handle,
          get_session(conn, :auth_browser_binding),
          nonempty(params["verification"]),
          nonempty(params["invitation"]),
          data
        )
      end

    case result do
      {:error, :rate_limited} ->
        failure(conn, :rate_limited)

      {:error, _reason} ->
        render_onboarding(conn, handle, params["verification"],
          error:
            dgettext(
              "errors",
              "Account setup could not be completed. If you already have an account, sign in and link this method from your account settings."
            )
        )

      success ->
        complete(conn, success)
    end
  end

  def submit_onboarding(conn, _params), do: failure(conn, :invalid_callback)

  def unlink(conn, %{"id" => id}) do
    with {:ok, session, user} <- BrowserSession.current(conn) do
      case Federation.unlink(user, session, id) do
        {:ok, _identity} ->
          conn
          |> put_flash(:info, dgettext("common", "Sign-in method removed."))
          |> put_status(:see_other)
          |> redirect(to: ~p"/account/identities")

        {:error, :reauthentication_required} ->
          reauthenticate(conn)

        {:error, :last_sign_in_method} ->
          conn
          |> put_flash(
            :error,
            dgettext("errors", "Add another sign-in method before removing this one.")
          )
          |> put_status(:see_other)
          |> redirect(to: ~p"/account/identities")

        {:error, _reason} ->
          conn
          |> put_status(:not_found)
          |> render_error(
            dgettext("errors", "Sign-in method not found."),
            ~p"/account/identities"
          )
      end
    else
      _ -> redirect(conn, to: ~p"/login")
    end
  end

  defp complete(conn, result) do
    LoginController.complete(conn, result, fn status, _message ->
      conn
      |> put_status(status)
      |> render_error(dgettext("errors", "This sign-in could not be completed."), ~p"/login")
    end)
  end

  defp render_onboarding(conn, handle, verification, assigns \\ []) do
    case Federation.onboarding(handle, get_session(conn, :auth_browser_binding)) do
      {:ok, %{provider_email: email}} ->
        conn
        |> put_layout(html: false)
        |> render(:onboarding,
          page_title: dgettext("common", "Finish account setup"),
          handle: handle,
          email: email,
          verification: verification,
          info: assigns[:info],
          error: assigns[:error]
        )

      _ ->
        failure(conn, :invalid_callback)
    end
  end

  defp reauthenticate(conn) do
    conn
    |> put_status(:see_other)
    |> redirect(to: ~p"/reauthenticate?#{%{return_to: "/account/identities"}}")
  end

  defp failure(conn, :rate_limited) do
    conn
    |> put_status(:too_many_requests)
    |> render_error(dgettext("errors", "Too many attempts. Try again later."), ~p"/login")
  end

  defp failure(conn, :provider_cancelled) do
    render_error(conn, dgettext("errors", "Sign-in was cancelled."), ~p"/login")
  end

  defp failure(conn, _reason) do
    conn
    |> put_status(:bad_request)
    |> render_error(
      dgettext("errors", "This sign-in attempt could not be completed. Start a new sign-in."),
      ~p"/login"
    )
  end

  defp render_error(conn, message, retry_path) do
    conn
    |> put_view(html: LoginHTML)
    |> put_layout(html: false)
    |> render(:error,
      page_title: dgettext("common", "Sign-in error"),
      error: message,
      retry_path: retry_path
    )
  end

  defp limit(conn, kind, max),
    do: RateLimit.take(kind, to_string(:inet.ntoa(conn.remote_ip)), max)

  defp nonempty(value) when is_binary(value) and value != "", do: value
  defp nonempty(_value), do: nil
end
