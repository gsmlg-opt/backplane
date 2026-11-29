defmodule Backplane.Api.Auth.TokenController do
  use Backplane.Api, :controller

  @behaviour Backplane.Oauth.TokenApplication

  alias Backplane.Api.Auth.{Helpers, ResourceParams}
  alias Backplane.Auth
  alias Backplane.Auth.{Resources, TokenResources}
  alias Backplane.Oauth.Error
  alias Backplane.Oauth.TokenResponse

  @supported_grant_types ["authorization_code", "refresh_token"]

  def token(conn, %{"grant_type" => grant_type} = params)
      when grant_type in @supported_grant_types do
    case Helpers.check_client_enabled(conn, params) do
      :ok -> preflight_token(conn, params)
      {:error, :invalid_client} -> Helpers.json_error(conn, 401, "invalid_client")
    end
  end

  def token(conn, _params) do
    Helpers.json_error(conn, 400, "unsupported_grant_type")
  end

  @impl Backplane.Oauth.TokenApplication
  def token_success(conn, response), do: send_token_response(conn, response)

  @impl Backplane.Oauth.TokenApplication
  def token_error(conn, %Error{} = error) do
    case normalize_error(error) do
      {401, error_name} ->
        Helpers.json_error(conn, 401, error_name)

      {status, error_name} ->
        Helpers.json_error(conn, status, error_name, error.error_description)
    end
  end

  defp token_body(%TokenResponse{} = response) do
    %{
      access_token: response.access_token,
      token_type: "Bearer",
      expires_in: response.expires_in,
      refresh_token: response.refresh_token,
      id_token: response.id_token,
      scope: response.token && response.token.scope
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp preflight_token(conn, params) do
    validate = fn predecessor ->
      with {:ok, supplied} <- ResourceParams.form(conn, params),
           {:ok, row, resource} <- predecessor_binding(predecessor),
           true <-
             supplied == resource or (predecessor.type == "access_token" and is_nil(supplied)),
           :ok <- resource_available(row.client_id, resource),
           {:ok, snapshot} <- Auth.Grants.validate(row.id, row.client_id, row.sub, row.scope) do
        {:ok, {snapshot, resource, predecessor.type}}
      else
        false -> oauth_error(:invalid_target)
        {:error, :invalid_target} -> oauth_error(:invalid_target)
        _ -> oauth_error(:invalid_grant)
      end
    end

    persist = fn token, {snapshot, resource, predecessor_type} ->
      with {:ok, _} <- Auth.Grants.inherit(token.id, snapshot),
           :ok <- persist_binding(token, resource) do
        if predecessor_type == "access_token" do
          Auth.Audit.record(
            "token.refreshed",
            %{actor_type: "oauth_client", actor_id: token.client.id},
            %{target_type: "refresh_family", target_id: token.family_id}
          )
        end

        :ok
      else
        _ -> oauth_error(:server_error)
      end
    end

    replay = fn predecessor ->
      Auth.Audit.record(
        "token.refresh_reuse_detected",
        %{actor_type: "oauth_client", actor_id: predecessor.client.id},
        %{target_type: "refresh_family", target_id: predecessor.family_id}
      )

      :ok
    end

    Backplane.Oauth.token(conn, __MODULE__, validate: validate, persist: persist, replay: replay)
  end

  defp resource_available(_, nil), do: :ok

  defp resource_available(client_id, resource) do
    case Auth.OAuth.get_enabled_client(client_id) do
      nil ->
        {:error, :invalid_grant}

      client ->
        if Auth.OAuth.client_allows_resource?(client, resource),
          do: :ok,
          else: {:error, :invalid_target}
    end
  end

  defp predecessor_binding(%{type: "code"} = token),
    do: TokenResources.lookup_code(token.client.id, token.value)

  defp predecessor_binding(token),
    do: TokenResources.lookup_refresh(token.client.id, token.refresh_token)

  defp persist_binding(_, nil), do: :ok

  defp persist_binding(token, resource) do
    with {:ok, _} <-
           TokenResources.bind_issued("access_token", token.client.id, token.value, resource,
             atomic: true
           ),
         {:ok, claims} <- Auth.Tokens.verify_access_token(token.value),
         true <- claims["aud"] == Resources.uri(resource),
         do: :ok
  end

  defp oauth_error(:server_error),
    do:
      {:error,
       %Error{
         status: :internal_server_error,
         error: :server_error,
         error_description: "Token issuance failed."
       }}

  defp oauth_error(name),
    do:
      {:error, %Error{status: :bad_request, error: name, error_description: Atom.to_string(name)}}

  defp send_token_response(conn, response) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("pragma", "no-cache")
    |> json(token_body(response))
  end

  defp normalize_error(%Error{error: :invalid_client}), do: {401, "invalid_client"}

  # RFC 7636 mandates invalid_grant for missing or failed PKCE verification;
  # Boruta reports both as invalid_request.
  defp normalize_error(%Error{error: :invalid_request, error_description: description})
       when description in ["Code verifier is invalid.", "PKCE request invalid."],
       do: {400, "invalid_grant"}

  defp normalize_error(%Error{error: error, status: status}),
    do: {Plug.Conn.Status.code(status), to_string(error)}
end
