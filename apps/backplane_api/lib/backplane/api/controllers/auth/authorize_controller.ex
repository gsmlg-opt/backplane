defmodule Backplane.Api.Auth.AuthorizeController do
  use Backplane.Api, :controller

  @behaviour Backplane.Oauth.AuthorizeApplication

  alias Backplane.Api.Auth.{AuthorizationRequest, ResourceParams}
  alias Backplane.Auth
  alias Backplane.Auth.Schemas.AuthorizationTransaction
  alias Backplane.Api.Auth.{BrowserBinding, BrowserSession, ConsentController}
  alias Backplane.Oauth.Ecto.Client
  alias Backplane.Oauth.AuthorizeResponse
  alias Backplane.Oauth.Error

  def authorize(conn, params) do
    with :ok <- validate_untrusted_parameter_shapes(conn, params),
         {:ok, client} <- enabled_client(params),
         :ok <- validate_redirect_uri(client, params) do
      case prepare_before_login(conn, client, params) do
        {:ok, normalized_params} -> continue_authorize(conn, client, normalized_params)
        {:error, error} -> redirect_authorize_error(conn, params, error)
      end
    else
      _untrusted -> send_resp(conn, 400, "invalid_request")
    end
  end

  @impl Backplane.Oauth.AuthorizeApplication
  def authorize_success(conn, %AuthorizeResponse{} = response) do
    uri = response |> AuthorizeResponse.redirect_to_url() |> URI.parse()

    query =
      (uri.query || "")
      |> URI.decode_query()
      |> Map.put("iss", Backplane.WebOrigins.api_base_url())

    redirect(conn, external: URI.to_string(%{uri | query: URI.encode_query(query)}))
  end

  @impl Backplane.Oauth.AuthorizeApplication
  def authorize_error(conn, %Error{error: error}) do
    redirect_authorize_error(conn, conn.query_params, error)
  end

  defp enabled_client(%{"client_id" => client_id}) when is_binary(client_id) do
    case Auth.OAuth.resolve_protocol_client(client_id) do
      %Client{} = client -> {:ok, client}
      nil -> {:error, :invalid_client}
    end
  end

  defp enabled_client(_params), do: {:error, :invalid_request}

  defp validate_redirect_uri(client, %{"redirect_uri" => redirect_uri})
       when is_binary(redirect_uri),
       do: Auth.OAuth.validate_redirect_uri(client, redirect_uri)

  defp validate_redirect_uri(_client, _params), do: {:error, :invalid_request}

  defp validate_untrusted_parameter_shapes(conn, params) do
    if structured_query_parameter?(conn, "client_id") or
         structured_query_parameter?(conn, "redirect_uri") or
         not is_binary(params["client_id"]) or
         not is_binary(params["redirect_uri"]) do
      {:error, :invalid_request}
    else
      :ok
    end
  end

  defp prepare_before_login(conn, client, params) do
    with :ok <- validate_trusted_parameter_shapes(conn),
         {:ok, resource} <- ResourceParams.query(conn, params),
         {:ok, normalized_params} <- AuthorizationRequest.preflight(client, params, resource) do
      {:ok, normalized_params}
    end
  end

  defp validate_trusted_parameter_shapes(conn) do
    cond do
      structured_query_parameter?(conn, "state") -> {:error, :invalid_request}
      structured_query_parameter?(conn, "scope") -> {:error, :invalid_scope}
      true -> :ok
    end
  end

  defp structured_query_parameter?(conn, name),
    do: ResourceParams.structured_query_parameter?(conn, name)

  defp continue_authorize(conn, _client, params) do
    {conn, binding} = BrowserBinding.ensure(conn)
    prompt = String.split(params["prompt"] || "")
    silent = "none" in prompt

    attrs = %{
      params:
        Map.take(
          params,
          ~w(client_id redirect_uri response_type scope state nonce code_challenge code_challenge_method resource prompt max_age)
        )
    }

    with {:ok, session, user} <- BrowserSession.current(conn),
         false <- "login" in prompt or too_old?(session, params["max_age"]) do
      {:ok, token} =
        Auth.Transactions.new(
          AuthorizationTransaction,
          binding,
          Map.merge(attrs, %{user_id: user.id, session_id: session.id})
        )

      ConsentController.show(conn, %{"transaction" => token})
    else
      _ when silent ->
        redirect_authorize_error(conn, params, :login_required)

      _ ->
        {:ok, token} = Auth.Transactions.new(AuthorizationTransaction, binding, attrs)
        redirect(conn, to: "/login?" <> URI.encode_query(%{"transaction" => token}))
    end
  end

  defp too_old?(_session, nil), do: false

  defp too_old?(session, max_age),
    do:
      max_age == "0" or
        DateTime.diff(DateTime.utc_now(), session.authenticated_at) > String.to_integer(max_age)

  def redirect_authorize_error(conn, params, error) do
    uri = URI.parse(params["redirect_uri"])
    state = if structured_query_parameter?(conn, "state"), do: nil, else: params["state"]

    query =
      (uri.query || "")
      |> URI.decode_query()
      |> Map.drop(["code", "error_description", "state", "iss"])
      |> Map.put("iss", Backplane.WebOrigins.api_base_url())
      |> Map.put("error", to_string(error))
      |> maybe_put_state(state)

    redirect(conn, external: URI.to_string(%{uri | query: URI.encode_query(query)}))
  end

  defp maybe_put_state(query, state) when is_binary(state), do: Map.put(query, "state", state)
  defp maybe_put_state(query, _state), do: query
end
