defmodule Backplane.HostAgent.ConfiguredMCP do
  @moduledoc "Applies the gateway's per-host MCP selection and owns its MCP client connections."

  use GenServer

  alias Backplane.HostAgent.Services
  alias Backplane.McpProtocol.Client
  alias Backplane.McpProtocol.MCP.Response

  @registry __MODULE__.Registry
  @builtin_prefixes ~w(cdp day math host_agent)
  @reserved_prefixes ["memory" | @builtin_prefixes]
  @list_timeout 2_000
  @status_limit 100
  @status_timeout 150

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def apply_desired(%{"native_mcp_prefixes" => prefixes, "mcp_servers" => servers} = desired)
      when is_list(prefixes) and is_list(servers) do
    compatibility = desired["mcp_tool_name_compatibility"] == true
    GenServer.call(__MODULE__, {:apply, prefixes, servers, compatibility}, :infinity)
  end

  def apply_desired(_desired), do: :ok

  def native_prefixes, do: snapshot().native
  def tool_name_compatibility?, do: snapshot().tool_name_compatibility

  @doc "Reports registered local services and the current negotiation state of host MCP clients."
  def status_report(server \\ __MODULE__) do
    %{native: native, clients: clients} = GenServer.call(server, :snapshot, @status_timeout)
    native = native |> Services.services() |> Enum.map(& &1.prefix())

    registered =
      native |> Enum.filter(&reportable_prefix?/1) |> Enum.sort() |> Enum.take(@status_limit)

    selected =
      clients
      |> Enum.filter(fn {prefix, _client} -> reportable_prefix?(prefix) end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.take(@status_limit)

    servers =
      selected
      |> Task.async_stream(fn {_prefix, client} -> client_status(client) end,
        max_concurrency: @status_limit,
        timeout: @status_timeout * 2,
        on_timeout: :kill_task
      )
      |> Enum.zip_with(selected, fn result, {prefix, _client} ->
        status =
          case result do
            {:ok, status} -> status
            {:exit, _reason} -> "unavailable"
          end

        %{"prefix" => prefix, "status" => status}
      end)

    %{
      "native" => registered,
      "servers" => servers,
      "truncated" => map_size(clients) > length(selected) or length(native) > length(registered)
    }
  rescue
    _error -> nil
  catch
    :exit, _reason -> nil
  end

  defp reportable_prefix?(prefix),
    do:
      is_binary(prefix) and byte_size(prefix) in 1..255 and
        String.match?(prefix, ~r/\A[a-zA-Z0-9_.-]+\z/)

  defp client_status(nil), do: "unavailable"

  defp client_status(client) do
    case Client.get_protocol_info(client, timeout: @status_timeout) do
      %{negotiation_status: status}
      when status in [:connecting, :discovering, :initializing, :ready, :failed] ->
        Atom.to_string(status)

      _ ->
        "unavailable"
    end
  rescue
    ArgumentError -> "unavailable"
  catch
    :exit, _reason -> "unavailable"
  end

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
    :exit, {:noproc, _} -> %{native: nil, clients: %{}, tool_name_compatibility: false}
  end

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    {:ok, %{native: nil, clients: %{}, tool_name_compatibility: false}}
  end

  @impl true
  def handle_call(:snapshot, _from, state) do
    clients =
      Map.new(state.clients, fn {prefix, {_opts, client}} ->
        name = if client, do: elem(client, 0)
        {prefix, name}
      end)

    {:reply, %{state | clients: clients}, state}
  end

  def handle_call({:apply, prefixes, servers, compatibility}, _from, state) do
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

    {:reply, :ok, %{native: prefixes, clients: clients, tool_name_compatibility: compatibility}}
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
