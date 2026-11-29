defmodule Backplane.Api.Auth.ConsentController do
  use Backplane.Api, :controller

  alias Backplane.Api.Auth.{
    AuthorizationRequest,
    AuthorizeController,
    BrowserBinding,
    BrowserSession,
    ResourceParams
  }

  alias Backplane.Auth.{
    Accounts,
    Audit,
    Grants,
    OAuth,
    ResourceOwners,
    TokenResources,
    Transactions
  }

  alias Backplane.Auth.Schemas.AuthorizationTransaction
  alias Backplane.Oauth.Error
  alias Backplane.Repo

  plug :private_page

  def show(conn, %{"transaction" => token}), do: interact(conn, token, :show)
  def show(conn, _), do: invalid(conn)

  def decide(conn, %{"transaction" => token, "decision" => decision})
      when decision in ["allow", "deny", "switch"],
      do: interact(conn, token, decision)

  def decide(conn, _), do: invalid(conn)

  defp interact(conn, token, decision) do
    {conn, binding} = BrowserBinding.ensure(conn)

    with {:ok, session, user} <- BrowserSession.current(conn),
         {:ok, tx} <- Transactions.lookup(AuthorizationTransaction, token, binding),
         true <- tx.session_id == session.id and tx.user_id == user.id,
         %{} = client <- OAuth.resolve_protocol_client(tx.params["client_id"]),
         :ok <- OAuth.validate_redirect_uri(client, tx.params["redirect_uri"]) do
      case evaluate(tx, client, user) do
        {:ok, resource, params} ->
          choose(conn, tx, token, binding, client, {user, session}, {resource, params}, decision)

        {:error, reason} ->
          terminate(conn, tx, reason)
      end
    else
      _ -> invalid(conn)
    end
  end

  defp evaluate(tx, client, user) do
    with {:ok, resource} <- ResourceParams.saved(tx.params),
         {:ok, params} <- AuthorizationRequest.preflight(client, tx.params, resource),
         {:ok, params} <- AuthorizationRequest.for_user(client, user, params, resource) do
      {:ok, resource, params}
    end
  end

  defp choose(conn, tx, token, binding, client, {user, session}, {resource, params}, decision) do
    prompt = String.split(params["prompt"] || "")

    automatic =
      "consent" not in prompt and
        (Grants.covers?(user, client, resource, params["scope"]) or
           client.metadata["trusted_first_party"] == true)

    cond do
      decision == "switch" ->
        case Repo.transact(fn ->
               with {:ok, original} <-
                      Transactions.lookup(AuthorizationTransaction, token, binding, true),
                    true <- original.user_id == user.id and original.session_id == session.id,
                    {:ok, fresh} <-
                      Transactions.new(AuthorizationTransaction, binding, %{
                        params: original.params
                      }) do
                 Repo.delete!(original)
                 {:ok, fresh}
               else
                 _ -> {:error, :invalid_transaction}
               end
             end) do
          {:ok, fresh} ->
            conn
            |> put_status(:see_other)
            |> redirect(to: "/login?" <> URI.encode_query(%{"transaction" => fresh}))

          _ ->
            invalid(conn)
        end

      decision == "deny" ->
        Audit.record("consent.denied", user, %{target_type: "oauth_client", target_id: client.id})
        terminate(conn, tx, :access_denied)

      decision == "allow" and
          (tx.effective_scope != params["scope"] or tx.displayed_policy != policy(user, client)) ->
        terminate(conn, tx, :invalid_scope)

      decision == "allow" or automatic ->
        issue(conn, token, binding, params, user, session, automatic)

      "none" in prompt ->
        terminate(conn, tx, :consent_required)

      true ->
        Repo.update!(
          Ecto.Changeset.change(tx,
            effective_scope: params["scope"],
            displayed_policy: policy(user, client)
          )
        )

        conn
        |> private_page([])
        |> put_view(html: Backplane.Api.Auth.ConsentHTML)
        |> put_layout(html: false)
        |> render(:show,
          token: token,
          page_title: "Authorize application",
          client: client,
          user: user,
          params: params
        )
    end
  end

  defp issue(conn, token, binding, params, user, session, automatic) do
    owner = %{
      ResourceOwners.from_user(user)
      | authenticated_at: session.authenticated_at,
        authentication_methods: session.amr
    }

    persist = fn code ->
      with {:ok, tx} <- Transactions.lookup(AuthorizationTransaction, token, binding, true),
           %{active: true} = current <- Accounts.lock_user!(user.id),
           {:ok, %{id: session_id}, _} when session_id == session.id <-
             BrowserSession.current(conn),
           %{} = client <- OAuth.resolve_protocol_client(tx.params["client_id"]),
           :ok <- OAuth.validate_redirect_uri(client, tx.params["redirect_uri"]),
           {:ok, resource, ^params} <- evaluate(tx, client, current),
           true <- tx.session_id == session.id and tx.user_id == user.id,
           true <-
             (automatic and
                (Grants.covers?(current, client, resource, params["scope"]) or
                   client.metadata["trusted_first_party"] == true)) or
               (!automatic and tx.effective_scope == params["scope"] and
                  tx.displayed_policy == policy(current, client)),
           grant <- Grants.allow!(current, client, resource, params["scope"]),
           {:ok, _} <- Grants.snapshot(code.id, grant, current),
           :ok <- bind(code, client.id, resource) do
        Repo.delete!(tx)

        Audit.record("consent.allowed", current, %{target_type: "auth_grant", target_id: grant.id})

        :ok
      else
        {:error, :binding_failed} ->
          {:error,
           %Error{
             status: :internal_server_error,
             error: :server_error,
             error_description: "Code binding failed."
           }}

        _ ->
          {:error,
           %Error{
             status: :bad_request,
             error: :access_denied,
             error_description: "Authorization changed. Restart sign-in."
           }}
      end
    end

    conn
    |> Map.put(:query_params, params)
    |> Backplane.Oauth.authorize(owner, AuthorizeController, persist: persist)
  end

  defp policy(user, client) do
    state =
      {user.security_version, user.authorization_version, client.name, client.redirect_uris,
       client.metadata, client.metadata_revision,
       Enum.sort(Enum.map(client.authorized_scopes, & &1.name))}

    Transactions.digest(:erlang.term_to_binary(state))
  end

  defp bind(_, _, nil), do: :ok

  defp bind(code, client_id, resource) do
    with {:ok, _} <-
           TokenResources.bind_issued("code", client_id, code.value, resource, atomic: true),
         do: :ok
  end

  defp terminate(conn, tx, error) do
    case Repo.delete(tx, stale_error_field: :id) do
      {:ok, _} -> AuthorizeController.redirect_authorize_error(conn, tx.params, error)
      {:error, _} -> invalid(conn)
    end
  end

  defp invalid(conn),
    do:
      conn
      |> put_status(:bad_request)
      |> put_layout(html: false)
      |> put_view(html: Backplane.Api.Auth.ConsentHTML)
      |> render(:invalid, page_title: "Authorization unavailable")

  defp private_page(conn, _),
    do:
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("referrer-policy", "no-referrer")
end
