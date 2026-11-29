defmodule Backplane.MCP.HostAgentProxy do
  @moduledoc "Selects which Backplane MCP namespaces can be used through each host agent."

  alias Backplane.Proxy.Upstreams
  alias Backplane.Registry.{Namespace, ToolRegistry}
  alias Backplane.Skills.{Host, Hosts}

  @reserved ~w(admin diagnostics host_agent hub memory skill system)

  @doc "Return managed services and configured upstream servers available for host selection."
  def catalog do
    registered =
      ToolRegistry.list_all()
      |> Enum.flat_map(fn tool ->
        case source(tool) do
          {kind, prefix} -> [entry(kind, prefix, prefix, true)]
          nil -> []
        end
      end)
      |> Map.new(&{&1.id, &1})

    Upstreams.list()
    |> Enum.reduce(registered, fn upstream, entries ->
      prefix = Namespace.normalize_prefix(upstream.prefix)

      if prefix in @reserved do
        entries
      else
        server = entry(:upstream, prefix, upstream.name, upstream.enabled)
        Map.put(entries, server.id, server)
      end
    end)
    |> Map.values()
    |> Enum.sort_by(&{&1.kind, &1.name, &1.prefix})
  end

  @doc "Save the host's selected Backplane server namespaces."
  def configure(%Host{} = host, ids) when is_list(ids) do
    valid = MapSet.new(catalog(), & &1.id)

    if Enum.all?(ids, &MapSet.member?(valid, &1)) do
      Hosts.update_agent(host, %{mcp_proxy_selection: Enum.uniq(ids)})
    else
      {:error, :invalid_mcp_selection}
    end
  end

  def configure(%Host{}, _ids), do: {:error, :invalid_mcp_selection}

  @doc "Check registered tool ownership as well as the selected namespace."
  def allowed?(%Host{mcp_proxy_selection: selection}, tool) do
    case source(tool) do
      {kind, prefix} -> source_id(kind, prefix) in selection
      nil -> false
    end
  end

  def allowed?(_host, _tool), do: false

  defp source(%{origin: {kind, prefix}, name: name})
       when kind in [:managed, :upstream] and prefix not in @reserved do
    if String.starts_with?(name, prefix <> "::"), do: {kind, prefix}
  end

  defp source(_tool), do: nil

  defp entry(kind, prefix, name, enabled) do
    %{id: source_id(kind, prefix), kind: kind, prefix: prefix, name: name, enabled: enabled}
  end

  defp source_id(kind, prefix), do: "#{kind}:#{prefix}"
end
