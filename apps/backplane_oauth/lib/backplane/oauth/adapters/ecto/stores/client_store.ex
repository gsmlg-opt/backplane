# credo:disable-for-this-file Credo.Check.Warning.SpecWithStruct
defmodule Backplane.Oauth.Ecto.ClientStore do
  @moduledoc false

  import Backplane.Oauth.Config, only: [cache_backend: 0, cache_credentials?: 0]

  alias Backplane.Oauth.Client

  @spec get_client(String.t()) ::
          {:ok, token :: Backplane.Oauth.Client.t()} | {:error, reason :: String.t()}
  def get_client(id) do
    case get_by_id(id) do
      {:ok, nil} -> {:error, "Client not cached."}
      {:ok, %Client{} = client} -> {:ok, client}
    end
  end

  defp get_by_id(id) do
    if cache_credentials?(), do: cache_backend().get({Client, id}), else: {:ok, nil}
  end

  def authorized_scopes(%Client{id: id}) do
    case get_by_id(id) do
      {:ok, nil} -> {:error, "Client not cached."}
      {:ok, %Client{} = client} -> {:ok, client.authorized_scopes}
    end
  end

  @spec put(client :: Backplane.Oauth.Client.t()) ::
          {:ok, client :: Backplane.Oauth.Client.t()} | {:error, reason :: String.t()}
  def put(client) do
    with :ok <- maybe_put(client) do
      {:ok, client}
    end
  end

  defp maybe_put(client) do
    if cache_credentials?(), do: cache_backend().put({Client, client.id}, client), else: :ok
  end

  @spec invalidate(client :: %Client{}) :: :ok
  def invalidate(client) do
    if cache_credentials?(), do: cache_backend().delete({Client, client.id}), else: :ok
  end
end
