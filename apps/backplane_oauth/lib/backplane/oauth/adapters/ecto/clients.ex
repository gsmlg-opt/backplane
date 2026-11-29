defmodule Backplane.Oauth.Ecto.Clients do
  @moduledoc false

  @behaviour Backplane.Oauth.Clients
  @behaviour Backplane.Oauth.Openid.Clients

  import Backplane.Oauth.Config, only: [repo: 0]
  import Backplane.Oauth.Ecto.OauthMapper, only: [to_oauth_schema: 1]

  alias Backplane.Oauth.Ecto.QueryOptions
  alias Backplane.Oauth.Ecto
  alias Backplane.Oauth.Ecto.ClientStore
  alias Backplane.Oauth.HttpClient
  alias Backplane.Oauth

  @impl Backplane.Oauth.Clients
  def get_client(id) do
    if repo().in_transaction?() do
      get_client(:from_database, id)
    else
      case get_client(:from_cache, id) do
        {:ok, client} -> client
        {:error, _reason} -> get_client(:from_database, id)
      end
    end
  end

  @doc false
  def resolve_protocol_client(id) when is_binary(id) do
    case lookup_protocol_client(id) do
      %Ecto.Client{} = client -> to_oauth_schema(client)
      nil -> nil
    end
  end

  def resolve_protocol_client(_), do: nil

  @doc false
  def lookup_protocol_client("https://" <> _ = id) do
    if byte_size(id) <= 1024 and String.valid?(id) and not String.contains?(id, <<0>>) do
      repo().get_by(
        Ecto.Client,
        [public_identifier: id, registration_source: "cimd"],
        QueryOptions.credentials()
      )
    end
  end

  def lookup_protocol_client(id) do
    case Ecto.Client.protocol_uuid(id) do
      {:ok, uuid} ->
        case repo().get(Ecto.Client, uuid, QueryOptions.credentials()) do
          %Ecto.Client{public_identifier: nil, registration_source: "static"} = client -> client
          _ -> nil
        end

      :error ->
        if Ecto.Client.static_protocol_id?(id) do
          repo().get_by(
            Ecto.Client,
            [public_identifier: id, registration_source: "static"],
            QueryOptions.credentials()
          )
        end
    end
  end

  defp get_client(:from_cache, id), do: ClientStore.get_client(id)

  defp get_client(:from_database, id) do
    with {:ok, id} <- Elixir.Ecto.UUID.cast(id),
         %Ecto.Client{} = row <- repo().get(Ecto.Client, id, QueryOptions.credentials()) do
      client = to_oauth_schema(row)
      unless repo().in_transaction?(), do: ClientStore.put(client)
      client
    else
      _error -> nil
    end
  end

  def invalidate(client) do
    ClientStore.invalidate(client)
  end

  @impl Backplane.Oauth.Clients
  def authorized_scopes(client) do
    if repo().in_transaction?() do
      client.authorized_scopes
    else
      case ClientStore.authorized_scopes(client) do
        {:ok, authorized_scopes} -> authorized_scopes
        {:error, _reason} -> authorized_scopes(:from_database, client)
      end
    end
  end

  @impl Backplane.Oauth.Clients
  def list_clients_jwk do
    clients = repo().all(Ecto.Client, QueryOptions.credentials())

    Enum.map(clients, &rsa_key/1)
    |> Enum.uniq_by(fn %{"kid" => kid} -> kid end)
  end

  @impl Backplane.Oauth.Openid.Clients
  def create_client(registration_params) do
    with {:ok, client} <-
           %Ecto.Client{}
           |> Ecto.Client.registration_changeset(registration_params)
           |> repo().insert(QueryOptions.credentials()) do
      client |> to_oauth_schema() |> ClientStore.put()
    end
  end

  @impl Backplane.Oauth.Openid.Clients
  def refresh_jwk_from_jwks_uri(client_id) do
    with %Ecto.Client{jwks_uri: "" <> jwks_uri} = client <-
           repo().get(Ecto.Client, client_id, QueryOptions.credentials()),
         %URI{scheme: "" <> _scheme} <- URI.parse(jwks_uri),
         {:ok, %{body: jwks, status: 200}} <-
           HttpClient.get(jwks_uri, client.trusted_authorities, client.trusted_hosts),
         {:ok, %{"keys" => [jwk]}} <- Formata.JSON.decode(jwks),
         {:ok, %Ecto.Client{jwt_public_key: jwt_public_key}} <-
           Ecto.Client.update_changeset(client, %{
             jwk: jwk,
             token_endpoint_jwt_auth_alg: jwk["alg"]
           })
           |> repo().update(QueryOptions.credentials()) do
      {:ok, jwt_public_key}
    else
      {:error, error} ->
        {:error, error}

      _ ->
        {:error, "Could not refresh client jwk with jwks_uri."}
    end
  end

  defp authorized_scopes(:from_database, %Oauth.Client{id: id}) do
    case repo().get(Ecto.Client, id, QueryOptions.credentials()) do
      %Ecto.Client{} = client ->
        {:ok, client} = to_oauth_schema(client) |> ClientStore.put()
        client.authorized_scopes

      nil ->
        []
    end
  end

  defp rsa_key(%Ecto.Client{public_key: public_key, private_key: private_key}) do
    {_type, jwk} = public_key |> :jose_jwk.from_pem() |> :jose_jwk.to_map()

    Map.put(jwk, "kid", Oauth.Client.Crypto.kid_from_private_key(private_key))
  end
end
