defmodule Backplane.Skills.AgentMcpServers do
  @moduledoc """
  Context for managing MCP server configurations that run on host agents.
  """

  import Ecto.Query

  alias Backplane.Repo
  alias Backplane.Settings
  alias Backplane.Skills.{AgentMcpServer, Host, Hosts}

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
        broadcast_changed({:ok, prefix})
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
      |> Enum.sort_by(&{is_nil(&1.host_id), &1.id})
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

  @doc "List all agent MCP server configs ordered by name."
  @spec list() :: [AgentMcpServer.t()]
  def list do
    AgentMcpServer |> order_by(:name) |> Repo.all()
  end

  @doc "List agent MCP server configs for a specific host (including global ones)."
  @spec list_for_host(Ecto.UUID.t()) :: [AgentMcpServer.t()]
  def list_for_host(host_id) do
    AgentMcpServer
    |> where([s], is_nil(s.host_id) or s.host_id == ^host_id)
    |> order_by(:name)
    |> Repo.all()
  end

  @doc "List enabled agent MCP server configs for a specific host (including global ones)."
  @spec list_enabled_for_host(Ecto.UUID.t()) :: [AgentMcpServer.t()]
  def list_enabled_for_host(host_id) do
    AgentMcpServer
    |> where([s], s.enabled == true and (is_nil(s.host_id) or s.host_id == ^host_id))
    |> order_by(:name)
    |> Repo.all()
  end

  @doc "Get an agent MCP server config by ID."
  @spec get!(Ecto.UUID.t()) :: AgentMcpServer.t()
  def get!(id), do: Repo.get!(AgentMcpServer, id)

  @doc "Create a new agent MCP server config."
  @spec create(map()) :: {:ok, AgentMcpServer.t()} | {:error, Ecto.Changeset.t()}
  def create(attrs) do
    result =
      %AgentMcpServer{}
      |> AgentMcpServer.changeset(attrs)
      |> Repo.insert()

    broadcast_changed(result)
    result
  end

  @doc "Update an agent MCP server config."
  @spec update(AgentMcpServer.t(), map()) ::
          {:ok, AgentMcpServer.t()} | {:error, Ecto.Changeset.t()}
  def update(%AgentMcpServer{} = server, attrs) do
    result =
      server
      |> AgentMcpServer.changeset(attrs)
      |> Repo.update()

    broadcast_changed(result)
    result
  end

  @doc "Delete an agent MCP server config."
  @spec delete(AgentMcpServer.t()) :: {:ok, AgentMcpServer.t()} | {:error, Ecto.Changeset.t()}
  def delete(%AgentMcpServer{} = server) do
    result = Repo.delete(server)
    broadcast_changed(result)
    result
  end

  @doc "Build a changeset for an agent MCP server."
  @spec change(AgentMcpServer.t(), map()) :: Ecto.Changeset.t()
  def change(%AgentMcpServer{} = server, attrs \\ %{}) do
    AgentMcpServer.changeset(server, attrs)
  end

  defp broadcast_changed({:ok, _server}) do
    if Process.whereis(Backplane.PubSub) do
      Phoenix.PubSub.broadcast(Backplane.PubSub, @topic, :agent_mcp_servers_changed)
    end
  end

  defp broadcast_changed(_), do: :ok
end
