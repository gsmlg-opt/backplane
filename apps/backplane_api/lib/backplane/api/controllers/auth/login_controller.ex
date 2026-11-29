defmodule Backplane.Api.Auth.LoginController do
  use Backplane.Api, :controller

  alias Backplane.Api.Auth.{BrowserBinding, BrowserSession, LoginHTML}
  alias Backplane.Auth.{Authentication, Federation}

  @account_paths ~w(/account /account/profile /account/security /account/identities /account/sessions /account/applications)

  def new(conn, params) do
    {conn, binding} = BrowserBinding.ensure(conn)

    case Authentication.start_login(binding, params["transaction"]) do
      {:ok, token} -> render_login(conn, token)
      {:error, _reason} -> expired(conn)
    end
  end

  def new_reauth(conn, params) do
    {conn, binding} = BrowserBinding.ensure(conn)
    path = return_path(params["return_to"])

    with {:ok, session, _user} <- BrowserSession.current(conn),
         {:ok, token} <- Authentication.start_reauth(binding, session, path) do
      render_login(conn, token)
    else
      {:error, :login_required} -> redirect(conn, to: ~p"/login")
      {:error, _reason} -> expired(conn)
    end
  end

  def create(conn, %{"email" => email, "password" => password} = params)
      when is_binary(email) and is_binary(password) do
    {conn, binding} = BrowserBinding.ensure(conn)

    with {:ok, token} <- login_transaction(conn, binding, params["login_transaction"]) do
      conn
      |> complete(
        Authentication.password(token, binding, email, password, BrowserSession.attrs(conn)),
        fn status, message ->
          conn |> put_status(status) |> render_login(token, message, email)
        end
      )
    else
      {:error, _reason} -> expired(conn)
    end
  end

  def create(conn, _params), do: expired(conn)

  def new_mfa(conn, %{"transaction" => token}) when is_binary(token) do
    {conn, binding} = BrowserBinding.ensure(conn)

    if Authentication.mfa_pending?(token, binding) do
      render_mfa(conn, token)
    else
      expired(conn)
    end
  end

  def new_mfa(conn, _params), do: expired(conn)

  def verify_mfa(conn, %{"login_transaction" => token, "code" => code})
      when is_binary(token) and is_binary(code) do
    {conn, binding} = BrowserBinding.ensure(conn)

    conn
    |> complete(
      Authentication.mfa(token, binding, code, BrowserSession.attrs(conn)),
      fn status, message ->
        conn
        |> put_status(status)
        |> render_mfa(token, mfa_message(status, message))
      end
    )
  end

  def verify_mfa(conn, _params), do: expired(conn)

  def delete(conn, _params) do
    case BrowserSession.revoke(conn) do
      {:error, _reason} ->
        conn
        |> put_status(:service_unavailable)
        |> render_error(
          dgettext("errors", "Sign-out could not be completed. Try again."),
          ~p"/account"
        )

      _ok ->
        conn = configure_session(conn, drop: true)

        if conn.request_path == "/oauth/logout" do
          send_resp(conn, 204, "")
        else
          conn |> put_status(:see_other) |> redirect(to: ~p"/login")
        end
    end
  end

  defp login_transaction(_conn, _binding, token) when is_binary(token), do: {:ok, token}

  defp login_transaction(%{request_path: "/oauth/login"}, binding, nil),
    do: Authentication.start_login(binding, nil)

  defp login_transaction(_conn, _binding, _token), do: {:error, :invalid_transaction}

  @doc false
  def complete(conn, {:ok, %{token: token} = result}, _failure) do
    target =
      case result[:authorization] do
        nil -> return_path(result[:return_to])
        transaction -> ~p"/oauth/consent?#{%{transaction: transaction}}"
      end

    conn
    |> BrowserSession.establish(token)
    |> put_status(:see_other)
    |> redirect(to: target)
  end

  def complete(conn, {:mfa_required, token}, _failure) do
    conn
    |> put_status(:see_other)
    |> redirect(to: ~p"/login/mfa?#{%{transaction: token}}")
  end

  def complete(conn, {:error, reason}, _failure)
      when reason in [:invalid_transaction, :expired_transaction],
      do: expired(conn)

  def complete(_conn, {:error, :rate_limited}, failure),
    do: failure.(:too_many_requests, dgettext("errors", "Too many attempts. Try again later."))

  def complete(_conn, {:error, _reason}, failure),
    do: failure.(:unauthorized, dgettext("errors", "Invalid email or password"))

  defp return_path(path) when path in @account_paths, do: path
  defp return_path(_path), do: ~p"/account"

  defp render_login(conn, token, error \\ nil, email \\ nil) do
    {id, action, title} =
      case conn.request_path do
        "/oauth/login" ->
          {"oauth-login-form", ~p"/oauth/login", dgettext("common", "Sign in")}

        "/reauthenticate" ->
          {"reauthenticate-form", ~p"/reauthenticate",
           dgettext("common", "Confirm your identity")}

        _path ->
          {"login-form", ~p"/login", dgettext("common", "Sign in")}
      end

    conn
    |> put_layout(html: false)
    |> render(:new,
      id: id,
      action: action,
      page_title: title,
      token: token,
      error: error,
      email: email,
      providers: Federation.providers()
    )
  end

  defp render_mfa(conn, token, error \\ nil) do
    conn
    |> put_layout(html: false)
    |> render(:mfa,
      page_title: dgettext("common", "Verify your sign-in"),
      token: token,
      error: error
    )
  end

  defp mfa_message(:unauthorized, _message),
    do: dgettext("errors", "Enter a valid authenticator or recovery code.")

  defp mfa_message(_status, message), do: message

  defp expired(conn) do
    conn
    |> put_status(:bad_request)
    |> render_error(
      dgettext("errors", "This sign-in attempt has expired. Start a new sign-in."),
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
end
