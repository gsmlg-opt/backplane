defmodule Backplane.HostAgent.ConfiguredMCP do
  @moduledoc "Applies the gateway's per-host MCP selection and owns its MCP client connections."

  use GenServer

  alias Backplane.McpProtocol.Client
  alias Backplane.McpProtocol.MCP.Response

  @registry __MODULE__.Registry
  @builtin_prefixes ~w(cdp day math host_agent)
  @reserved_prefixes ["memory" | @builtin_prefixes]
  @list_timeout 2_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def apply_desired(%{"native_mcp_prefixes" => prefixes, "mcp_servers" => servers})
      when is_list(prefixes) and is_list(servers) do
    GenServer.call(__MODULE__, {:apply, prefixes, servers}, :infinity)
  end

  def apply_desired(_desired), do: :ok

  def native_prefixes, do: snapshot().native

  def native_enabled?(prefix) when prefix in @builtin_prefixes do
    prefixes = native_prefixes()
    is_nil(prefixes) or prefix in prefixes
  end

  def list_tools do
    snapshot().clients
    |> Task.async_stream(&client_tools/1,
      max_concurrency: 8,
      timeout: @list_timeout + 1_500,
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, tools} -> tools
      {:exit, _} -> []
    end)
  end

  def call_tool(prefix, name, args) do
    case Map.fetch(snapshot().clients, prefix) do
      {:ok, nil} -> {:error, "Host MCP server is unavailable"}
      {:ok, client} -> call_client_tool(client, name, args)
      :error -> :unconfigured
    end
  end

  defp call_client_tool(client, name, args) do
    with :ok <- Client.await_ready(client, timeout: @list_timeout),
         {:ok, %Response{result: result}} when is_map(result) <-
           Client.call_tool(client, name, args) do
      {:ok, result}
    else
      _ -> {:error, "Host MCP server is unavailable"}
    end
  catch
    :exit, _ -> {:error, "Host MCP server is unavailable"}
  end

  defp client_tools({_prefix, nil}), do: []

  defp client_tools({prefix, client}) do
    with :ok <- Client.await_ready(client, timeout: @list_timeout),
         {:ok, %Response{result: %{"tools" => tools}}} when is_list(tools) <-
           Client.list_tools(client, timeout: @list_timeout) do
      for %{"name" => name} = tool <- tools, is_binary(name) and name != "" do
        %{tool | "name" => prefix <> "::" <> name}
      end
    else
      _ -> []
    end
  catch
    :exit, _ -> []
  end

  defp snapshot do
    GenServer.call(__MODULE__, :snapshot, :infinity)
  catch
    :exit, {:noproc, _} -> %{native: nil, clients: %{}}
  end

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    {:ok, %{native: nil, clients: %{}}}
  end

  @impl true
  def handle_call(:snapshot, _from, state) do
    clients =
      Map.new(state.clients, fn {prefix, {_opts, client}} ->
        name = if client, do: elem(client, 0)
        {prefix, name}
      end)

    {:reply, %{native: state.native, clients: clients}, state}
  end

  def handle_call({:apply, prefixes, servers}, _from, state) do
    desired = Map.new(Enum.flat_map(servers, &server_options/1))

    {kept, retired} =
      Enum.split_with(state.clients, fn
        {prefix, {opts, {_name, pid}}} -> Map.get(desired, prefix) == opts and Process.alive?(pid)
        {_prefix, {_opts, nil}} -> false
      end)

    Enum.each(retired, &stop_entry/1)

    clients =
      Enum.reduce(desired, Map.new(kept), fn {prefix, opts}, clients ->
        Map.put_new_lazy(clients, prefix, fn -> {opts, start_client(opts)} end)
      end)

    {:reply, :ok, %{native: prefixes, clients: clients}}
  end

  @impl true
  def handle_info({:EXIT, pid, _reason}, state) do
    clients =
      Map.new(state.clients, fn
        {prefix, {opts, {_name, ^pid}}} -> {prefix, {opts, nil}}
        entry -> entry
      end)

    {:noreply, %{state | clients: clients}}
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.clients, &stop_entry/1)
  end

  @impl true
  def format_status(status), do: Map.take(status, [:reason]) |> Map.put(:state, :redacted)

  defp start_client(transport) do
    key = make_ref()
    name = {:via, Registry, {@registry, {:client, key}}}

    case Client.start_link(
           name: name,
           transport_name: {:via, Registry, {@registry, {:transport, key}}},
           transport: transport,
           protocol_version: "2025-11-25",
           timeout: @list_timeout,
           client_info: %{
             "name" => "Backplane Host Agent",
             "version" => Backplane.HostAgent.version()
           }
         ) do
      {:ok, pid} -> {name, pid}
      {:error, _reason} -> nil
    end
  end

  defp stop_entry({_prefix, {_opts, nil}}), do: :ok

  defp stop_entry({_prefix, {_opts, {_name, pid}}}) do
    Supervisor.stop(pid, :shutdown, 5_000)
  catch
    :exit, {:noproc, _} -> :ok
  end

  defp server_options(%{"prefix" => prefix, "enabled" => true} = server)
       when is_binary(prefix) and prefix not in @reserved_prefixes do
    if String.match?(prefix, ~r/\A[a-zA-Z0-9_.-]+\z/) do
      case server do
        %{"transport" => "http", "url" => url} when is_binary(url) ->
          [{prefix, {:streamable_http, [url: url]}}]

        %{"transport" => "stdio", "command" => command, "args" => args, "env" => env}
        when is_binary(command) and is_list(args) and is_map(env) ->
          [{prefix, {:stdio, [command: command, args: args, env: env]}}]

        _ ->
          []
      end
    else
      []
    end
  end

  defp server_options(_server), do: []
end
