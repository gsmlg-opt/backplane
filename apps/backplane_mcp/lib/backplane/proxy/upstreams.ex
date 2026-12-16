defmodule Backplane.Proxy.Upstreams do
  @moduledoc "Context for managing MCP upstream server definitions."

  alias Backplane.OutboundProxies
  alias Backplane.Repo
  alias Backplane.Proxy.{McpUpstream, Pool}
  alias Backplane.Registry.ToolRegistry

  import Ecto.Query

  @pubsub Backplane.PubSub
  @topic "upstreams:changed"

  def list do
    McpUpstream
    |> order_by(:name)
    |> Repo.all()
  end

  def list_enabled do
    McpUpstream
    |> where([u], u.enabled == true)
    |> order_by(:name)
    |> Repo.all()
  end

  def get!(id), do: Repo.get!(McpUpstream, id)

  def get_by_name(name), do: Repo.get_by(McpUpstream, name: name)

  def create(attrs) do
    result =
      %McpUpstream{}
      |> McpUpstream.changeset(attrs)
      |> Repo.insert()

    case result do
      {:ok, upstream} ->
        broadcast(:created, upstream)
        {:ok, upstream}

      error ->
        error
    end
  end

  def update(%McpUpstream{} = upstream, attrs) do
    result =
      upstream
      |> McpUpstream.changeset(attrs)
      |> Repo.update()

    case result do
      {:ok, upstream} ->
        broadcast(:updated, upstream)
        {:ok, upstream}

      error ->
        error
    end
  end

  def delete(%McpUpstream{} = upstream) do
    case Repo.delete(upstream) do
      {:ok, upstream} ->
        stop_runtime(upstream)
        broadcast(:deleted, upstream)
        {:ok, upstream}

      error ->
        error
    end
  end

  def change(%McpUpstream{} = upstream, attrs \\ %{}) do
    McpUpstream.changeset(upstream, attrs)
  end

  @spec runtime_config(McpUpstream.t()) :: map()
  def runtime_config(%McpUpstream{} = upstream) do
    %{
      name: upstream.name,
      prefix: upstream.prefix,
      transport: upstream.transport,
      protocol_version: upstream.protocol_version || "2025-11-25",
      url: upstream.url,
      host_service_id: upstream.host_service_id,
      upstream_id: upstream.id,
      command: upstream.command,
      args: upstream.args || [],
      timeout: upstream.timeout_ms,
      refresh_interval: upstream.refresh_interval_ms,
      headers: upstream.headers || %{},
      credential: upstream.credential,
      auth_scheme: upstream.auth_scheme || "none",
      auth_header_name: upstream.auth_header_name
    }
  end

  def runtime_proxy(id) do
    query =
      from upstream in McpUpstream,
        where: upstream.id == ^id,
        left_join: proxy in OutboundProxies,
        on: upstream.outbound_proxy_id == proxy.id,
        select: {upstream.outbound_proxy_id, proxy.url}

    case Repo.one(query) do
      {nil, nil} -> {:ok, nil}
      {_id, url} when is_binary(url) -> OutboundProxies.resolve_url(url)
      _ -> {:error, :outbound_proxy_unavailable}
    end
  end

  def topic, do: @topic

  defp stop_runtime(upstream) do
    upstream.name
    |> runtime_pids_for_name()
    |> Enum.each(&Pool.stop_upstream/1)

    ToolRegistry.deregister_upstream(upstream.prefix)
    :ok
  end

  defp runtime_pids_for_name(name) do
    Pool.list_upstream_pids()
    |> Enum.filter(fn {_pid, status} -> status.name == name end)
    |> Enum.map(fn {pid, _status} -> pid end)
  end

  defp broadcast(event, upstream) do
    Phoenix.PubSub.broadcast(@pubsub, @topic, {:upstream_config, event, upstream})
  end
end
