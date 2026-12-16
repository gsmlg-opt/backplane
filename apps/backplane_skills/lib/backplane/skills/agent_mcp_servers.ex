defmodule Backplane.Skills.AgentMcpServers do
  @moduledoc """
  Context for managing MCP server configurations that run on host agents.
  """

  import Ecto.Query
  import Ecto.Changeset, only: [add_error: 3, changed?: 2]

  alias Backplane.Repo
  alias Backplane.Settings
  alias Backplane.Skills.{AgentMcpServer, AgentMcpServerHost, Host, Hosts}

  @topic "agent_mcp_servers"
  @builtins [
    {"cdp", "backplane_cdp"},
    {"day", "Day"},
    {"math", "Math"},
    {"host_agent", "Host Agent Tools"}
  ]

  @doc "Built-in services that can be exposed by a host agent."
  def builtins do
    for {prefix, name} <- @builtins do
      %{id: "builtin:" <> prefix, prefix: prefix, name: name, enabled: builtin_enabled?(prefix)}
    end
  end

  def set_builtin_enabled(prefix, enabled) when is_boolean(enabled) do
    if List.keymember?(@builtins, prefix, 0) do
      with :ok <- Settings.set(builtin_key(prefix), enabled) do
        builtin_id = "builtin:" <> prefix

        host_ids =
          Repo.all(
            from h in Host,
              where: is_nil(h.mcp_selection) or ^builtin_id in h.mcp_selection,
              select: h.id
          )

        broadcast_changed({:ok, prefix}, host_ids)
      end
    else
      {:error, :unknown_service}
    end
  end

  @doc "List the catalog entries that this host can select."
  def choices(%Host{} = host) do
    builtins = builtins()
    selected = host.mcp_selection || Enum.map(builtins, & &1.id)

    Enum.map(builtins ++ list_for_host(host.id), fn server ->
      %{
        id: server.id,
        prefix: server.prefix,
        name: server.name,
        enabled: server.enabled,
        selected: server.id in selected
      }
    end)
  end

  @doc "Replace one host's selection with entries from its catalog."
  def select_for_host(%Host{} = host, ids) when is_list(ids) do
    choices = Map.new(choices(host), &{&1.id, &1.prefix})
    prefixes = Enum.map(ids, &Map.get(choices, &1))

    if nil not in prefixes and Enum.uniq(prefixes) == prefixes do
      Hosts.update_agent(host, %{mcp_selection: ids})
    else
      {:error, :invalid_mcp_selection}
    end
  end

  def select_for_host(%Host{}, _ids), do: {:error, :invalid_mcp_selection}

  @doc "Resolve the host's enabled native prefixes and explicitly selected server definitions."
  def selected_for_host(%Host{} = host, servers) do
    builtins = builtins()
    selected = host.mcp_selection || Enum.map(builtins, & &1.id)

    native =
      for service <- builtins, service.enabled and service.id in selected, do: service.prefix

    external =
      servers
      |> Enum.filter(&(&1.id in selected))
      |> Enum.sort_by(&{&1.global, &1.id})
      |> Enum.uniq_by(& &1.prefix)

    {native, external}
  end

  defp builtin_enabled?(prefix), do: Settings.get(builtin_key(prefix)) != false
  defp builtin_key(prefix), do: "host_agent.mcp.#{prefix}.enabled"

  @doc "Subscribe to agent MCP server config changes."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe do
    Phoenix.PubSub.subscribe(Backplane.PubSub, @topic)
  end

  def subscribe_reload(host_id) do
    Phoenix.PubSub.subscribe(Backplane.PubSub, "host_mcp:#{host_id}")
  end

  def request_reload(host_id) do
    Phoenix.PubSub.broadcast(Backplane.PubSub, "host_mcp:#{host_id}", :reload_mcp)
  end

  @doc "List all agent MCP server configs ordered by name."
  @spec list() :: [AgentMcpServer.t()]
  def list do
    catalog() |> order_by(:name) |> Repo.all()
  end

  @doc "List agent MCP server configs for a specific host (including global ones)."
  @spec list_for_host(Ecto.UUID.t()) :: [AgentMcpServer.t()]
  def list_for_host(host_id) do
    for_host(host_id) |> Repo.all()
  end

  @doc "List enabled agent MCP server configs for a specific host (including global ones)."
  @spec list_enabled_for_host(Ecto.UUID.t()) :: [AgentMcpServer.t()]
  def list_enabled_for_host(host_id) do
    for_host(host_id) |> where(enabled: true) |> Repo.all()
  end

  defp for_host(host_id) do
    scoped = from h in AgentMcpServerHost, where: h.host_id == ^host_id, select: h.server_id
    from s in catalog(), where: s.global or s.id in subquery(scoped), order_by: s.name
  end

  defp catalog do
    from s in AgentMcpServer,
      select_merge: %{
        host_ids:
          type(
            fragment(
              "ARRAY(SELECT host_id FROM agent_mcp_server_hosts WHERE server_id = ? ORDER BY host_id)",
              s.id
            ),
            {:array, :binary_id}
          )
      }
  end

  @doc "Get an agent MCP server config by ID."
  @spec get!(Ecto.UUID.t()) :: AgentMcpServer.t()
  def get!(id), do: Repo.get!(catalog(), id)

  @doc "Create a new agent MCP server config."
  @spec create(map()) :: {:ok, AgentMcpServer.t()} | {:error, Ecto.Changeset.t()}
  def create(attrs), do: persist(%AgentMcpServer{}, attrs)

  @doc "Update an agent MCP server config."
  @spec update(AgentMcpServer.t(), map()) ::
          {:ok, AgentMcpServer.t()} | {:error, Ecto.Changeset.t()}
  def update(%AgentMcpServer{} = server, attrs), do: persist(server, attrs)

  defp persist(server, attrs) do
    result =
      Repo.transact(fn ->
        server = if server.id, do: lock_server(server.id), else: server
        previous_host_ids = selected_host_ids(server)

        with {:ok, saved} <- persist_scope(server, attrs) do
          {:ok, {saved, Enum.uniq(previous_host_ids ++ selected_host_ids(saved))}}
        end
      end)

    publish_result(result)
  end

  defp lock_server(id) do
    Repo.get!(lock(AgentMcpServer, "FOR UPDATE"), id)
    get!(id)
  end

  defp selected_host_ids(%AgentMcpServer{id: nil}), do: []

  defp selected_host_ids(%AgentMcpServer{} = server) do
    query = from h in Host, where: ^server.id in h.mcp_selection, select: h.id
    query = if server.global, do: query, else: where(query, [h], h.id in ^server.host_ids)
    Repo.all(query)
  end

  defp persist_scope(server, attrs) do
    changeset = AgentMcpServer.changeset(server, attrs)

    if changeset.valid? and (changed?(changeset, :host_ids) or changed?(changeset, :prefix)) do
      # Remove links before changing the prefix, which is part of their foreign key.
      if server.id do
        Repo.delete_all(from h in AgentMcpServerHost, where: h.server_id == ^server.id)
      end

      with {:ok, saved} <- Repo.insert_or_update(changeset) do
        assign_hosts(saved, changeset)
      end
    else
      Repo.insert_or_update(changeset)
    end
  end

  defp assign_hosts(saved, changeset) do
    Enum.reduce_while(saved.host_ids, {:ok, saved}, fn host_id, result ->
      case Repo.insert(AgentMcpServerHost.assignment(saved, host_id)) do
        {:ok, _} ->
          {:cont, result}

        {:error, assignment} ->
          {message, _} = assignment.errors[:host_id]
          {:halt, {:error, add_error(%{changeset | action: :validate}, :host_ids, message)}}
      end
    end)
  end

  @doc "Delete an agent MCP server config."
  @spec delete(AgentMcpServer.t()) :: {:ok, AgentMcpServer.t()} | {:error, Ecto.Changeset.t()}
  def delete(%AgentMcpServer{} = server) do
    result =
      Repo.transact(fn ->
        current = lock_server(server.id)
        host_ids = selected_host_ids(current)

        with {:ok, deleted} <- Repo.delete(current) do
          {:ok, {deleted, host_ids}}
        end
      end)

    publish_result(result)
  end

  @doc "Build a changeset for an agent MCP server."
  @spec change(AgentMcpServer.t(), map()) :: Ecto.Changeset.t()
  def change(%AgentMcpServer{} = server, attrs \\ %{}) do
    AgentMcpServer.changeset(server, attrs)
  end

  defp publish_result({:ok, {server, host_ids}}) do
    broadcast_changed({:ok, server}, host_ids)
    {:ok, server}
  end

  defp publish_result(error), do: error

  defp broadcast_changed({:ok, _server}, host_ids) do
    if Process.whereis(Backplane.PubSub) do
      Phoenix.PubSub.broadcast(Backplane.PubSub, @topic, :agent_mcp_servers_changed)
      Enum.each(host_ids, &request_reload/1)
    end

    :ok
  end
end
