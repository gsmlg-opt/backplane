defmodule Backplane.Oauth.Ecto.ScopeStore do
  @moduledoc false

  import Backplane.Oauth.Config, only: [cache_backend: 0, cache_credentials?: 0]

  alias Backplane.Oauth.Scope

  @spec get(:public | :all) :: {:ok, list(Scope.t())} | {:error, String.t()}
  def get(target) do
    if cache_credentials?() do
      case cache_backend().get({Scope, target}) do
        {:ok, nil} -> {:error, "Scopes not cached."}
        {:ok, scopes} -> {:ok, scopes}
      end
    else
      {:error, "Scopes not cached."}
    end
  end

  @spec invalidate(:public | :all) :: :ok
  def invalidate(:public) do
    if cache_credentials?(), do: cache_backend().delete({Scope, :public}), else: :ok
  end

  def invalidate(:all) do
    if cache_credentials?() do
      cache_backend().delete({Scope, :public})
      cache_backend().delete({Scope, :all})
    else
      :ok
    end
  end

  @spec put_public(list(Scope.t())) :: list(Scope.t()) | {:error, reason :: String.t()}
  def put_public(scopes) do
    put(scopes, :public)
  end

  @spec put_all(list(Scope.t())) :: list(Scope.t()) | {:error, reason :: String.t()}
  def put_all(scopes) do
    put(scopes, :all)
  end

  defp put(scopes, target) do
    with :ok <- maybe_put(scopes, target) do
      scopes
    end
  end

  defp maybe_put(scopes, target) do
    if cache_credentials?(), do: cache_backend().put({Scope, target}, scopes), else: :ok
  end
end
