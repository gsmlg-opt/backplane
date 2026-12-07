defmodule Backplane.MCP.HostAgentProxy do
  @moduledoc "Selects which Backplane MCP namespaces can be used through each host agent."

  alias Backplane.Proxy.Upstreams
  alias Backplane.Registry.{Namespace, ToolRegistry}
  alias Backplane.Settings
  alias Backplane.Skills.{Host, Hosts}

  @reserved ~w(admin diagnostics host_agent hub image memory skill system)
  @setting "host_agent.mcp.proxied.enabled_sources"

  def setting_key, do: @setting

  @doc "Return Backplane sources and their global forwarding state."
  def catalog do
    enabled = enabled_ids()
    sources = configured_sources()

    sources
    |> include_unavailable(enabled)
    |> Enum.map(fn {id, server} -> Map.put(server, :proxied, id in enabled) end)
    |> Enum.sort_by(&{&1.kind, &1.name, &1.prefix})
  end

  @doc "Return enabled sources and any saved exceptions for this host."
  def host_choices(%Host{mcp_proxy_disabled: disabled}) do
    enabled = enabled_ids()

    configured_sources()
    |> include_unavailable(enabled ++ disabled)
    |> Enum.filter(fn {id, _server} -> id in enabled or id in disabled end)
    |> Enum.map(fn {id, server} ->
      Map.merge(server, %{proxied: id in enabled, disabled_for_host: id in disabled})
    end)
    |> Enum.sort_by(&{&1.kind, &1.name, &1.prefix})
  end

  defp configured_sources do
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
  end

  @doc "Enable or disable selected Backplane sources for all hosts."
  def set_enabled(ids, enabled) when is_list(ids) and ids != [] and is_boolean(enabled) do
    valid = MapSet.new(catalog(), & &1.id)

    if Enum.all?(ids, &MapSet.member?(valid, &1)) do
      update_enabled(Enum.uniq(ids), enabled, 1)
    else
      {:error, :invalid_mcp_selection}
    end
  end

  def set_enabled(_ids, _enabled), do: {:error, :invalid_mcp_selection}

  @doc "Save sources disabled on one host."
  def set_disabled_for_host(%Host{} = host, ids) when is_list(ids) do
    valid = MapSet.new(host_choices(host), & &1.id)

    if Enum.all?(ids, &MapSet.member?(valid, &1)) do
      Hosts.update_agent(host, %{mcp_proxy_disabled: Enum.uniq(ids)})
    else
      {:error, :invalid_mcp_selection}
    end
  end

  def set_disabled_for_host(%Host{}, _ids), do: {:error, :invalid_mcp_selection}

  @doc "Resolve global policy and the host's exceptions once per request."
  def allowed_sources(%Host{mcp_proxy_disabled: disabled}) do
    enabled = MapSet.new(enabled_ids())
    MapSet.difference(enabled, MapSet.new(disabled))
  end

  def allowed_sources(nil), do: MapSet.new()

  @doc "Check registered tool ownership as well as the selected namespace."
  def allowed?(sources, tool) do
    case source(tool) do
      {kind, prefix} -> MapSet.member?(sources, source_id(kind, prefix))
      nil -> false
    end
  end

  defp enabled_ids, do: Settings.get(@setting)

  defp update_enabled(ids, enabled, retries) do
    current = enabled_ids()
    next = if enabled, do: Enum.uniq(current ++ ids), else: current -- ids

    case Settings.set_if(@setting, Enum.sort(next), [{@setting, current}]) do
      {:error, {:condition_failed, @setting}} when retries > 0 ->
        update_enabled(ids, enabled, retries - 1)

      result ->
        result
    end
  end

  defp include_unavailable(sources, ids) do
    Enum.reduce(ids, sources, fn id, entries ->
      case String.split(id, ":", parts: 2) do
        ["managed", prefix] ->
          Map.put_new(entries, id, entry(:managed, prefix, prefix, false))

        ["upstream", prefix] ->
          Map.put_new(entries, id, entry(:upstream, prefix, prefix, false))

        _ ->
          entries
      end
    end)
  end

  defp source(%{origin: {kind, prefix}, name: name})
       when kind in [:managed, :upstream] and is_binary(prefix) and is_binary(name) and
              prefix not in @reserved do
    if String.starts_with?(name, prefix <> "::"), do: {kind, prefix}
  end

  defp source(_tool), do: nil

  defp entry(kind, prefix, name, enabled) do
    %{id: source_id(kind, prefix), kind: kind, prefix: prefix, name: name, enabled: enabled}
  end

  defp source_id(kind, prefix), do: "#{kind}:#{prefix}"
end
