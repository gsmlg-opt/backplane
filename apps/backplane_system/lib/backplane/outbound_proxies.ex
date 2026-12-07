defmodule Backplane.OutboundProxies do
  @moduledoc "Operator-managed forward proxies shared by upstream connections."

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query

  alias Backplane.HTTPClient.Proxy
  alias Backplane.Repo
  alias Ecto.Multi

  @primary_key {:id, :binary_id, autogenerate: true}
  @tables ~w(llm_providers mcp_upstreams skill_sources plugin_sources monitor_api_accounts monitor_plans credentials embedding_providers auth_providers outbound_proxy_bindings)

  schema "outbound_proxies" do
    field :name, :string
    field :url, :string, redact: true
    timestamps(type: :utc_datetime_usec)
  end

  defmodule Binding do
    @moduledoc false
    use Ecto.Schema

    @primary_key {:key, :string, autogenerate: false}
    schema "outbound_proxy_bindings" do
      field :outbound_proxy_id, :binary_id
    end
  end

  def binding_id(key) do
    Repo.one(from b in Binding, where: b.key == ^key, select: b.outbound_proxy_id)
  end

  def resolve_binding(key) do
    from(b in Binding,
      join: proxy in __MODULE__,
      on: b.outbound_proxy_id == proxy.id,
      where: b.key == ^key,
      select: proxy.url
    )
    |> Repo.one()
    |> resolve_url()
  end

  def set_bindings(bindings) do
    bindings
    |> Enum.sort()
    |> Enum.reduce(Multi.new(), &put_binding/2)
    |> Repo.transact()
    |> case do
      {:ok, _} -> :ok
      {:error, _key, _changeset, _changes} -> {:error, :outbound_proxy_unavailable}
    end
  end

  defp put_binding({key, id}, multi) when id in [nil, ""] do
    Multi.delete_all(multi, key, from(b in Binding, where: b.key == ^key))
  end

  defp put_binding({key, id}, multi) do
    changeset =
      %Binding{key: key}
      |> cast(%{outbound_proxy_id: id}, [:outbound_proxy_id])
      |> validate_required([:outbound_proxy_id])
      |> foreign_key_constraint(:outbound_proxy_id)

    Multi.insert(multi, key, changeset,
      on_conflict: {:replace, [:outbound_proxy_id]},
      conflict_target: :key
    )
  end

  def list, do: Repo.all(from proxy in __MODULE__, order_by: proxy.name)

  def get(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(__MODULE__, id)
      :error -> nil
    end
  end

  def changeset(proxy, attrs \\ %{}) do
    proxy
    |> cast(attrs, [:name, :url])
    |> update_change(:name, &String.trim/1)
    |> update_change(:url, &String.trim/1)
    |> validate_required([:name, :url])
    |> validate_length(:name, max: 100)
    |> validate_change(:url, &validate_url/2)
    |> unique_constraint(:name)
  end

  def save(proxy, attrs),
    do: proxy |> changeset(attrs) |> Repo.insert_or_update(stale_error_field: :name)

  def delete(proxy) do
    proxy
    |> changeset()
    |> then(fn changeset ->
      Enum.reduce(@tables, changeset, fn table, acc ->
        foreign_key_constraint(acc, :id, name: table <> "_outbound_proxy_id_fkey")
      end)
    end)
    |> Repo.delete(stale_error_field: :id)
  end

  def url(%{outbound_proxy_id: ""}), do: {:ok, nil}

  def url(%{outbound_proxy_id: id}) when is_binary(id) do
    case get(id) do
      %__MODULE__{url: url} -> {:ok, url}
      nil -> {:error, :outbound_proxy_unavailable}
    end
  end

  def url(%{outbound_proxy_id: id}) when not is_nil(id), do: {:error, :outbound_proxy_unavailable}
  def url(_upstream), do: {:ok, nil}

  def resolve(upstream) do
    with {:ok, url} <- url(upstream), do: resolve_url(url)
  end

  def resolve_url(nil), do: {:ok, nil}

  def resolve_url(url) do
    case Proxy.from_url(url) do
      {:http, _host, _port, _opts} = proxy -> {:ok, proxy}
      _ -> {:error, :outbound_proxy_unavailable}
    end
  end

  def relay(upstream) do
    case resolve(upstream) do
      {:ok, nil} -> :environment
      {:ok, proxy} -> proxy
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_url(:url, value) do
    with false <- Regex.match?(~r/[[:space:][:cntrl:]\\\\]/, value),
         {:ok,
          %URI{
            scheme: "http",
            host: host,
            port: port,
            userinfo: nil,
            query: nil,
            fragment: nil,
            path: path
          }} <- URI.new(value),
         true <-
           is_binary(host) and host != "" and
             port in 1..65535 and path in [nil, "", "/"] do
      []
    else
      _ ->
        [
          url: "must be an HTTP proxy address without credentials, path, query or fragment"
        ]
    end
  end
end
