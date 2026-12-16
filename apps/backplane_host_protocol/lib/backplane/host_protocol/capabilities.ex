defmodule Backplane.HostProtocol.Capabilities do
  @moduledoc "Business versions negotiated after the private socket has selected its serializer."

  @api ~w(host_api.v2 host_api.v1)
  @bundle ~w(skill_bundle.v2 skill_bundle.v1)

  def offer("json_v2"), do: %{"host_api" => %{"mcp" => true, "protocol" => "host_api.v1"}}

  def offer("etf_v1") do
    %{
      "host_api" => %{"mcp" => true, "protocol" => "host_api.v1", "versions" => @api},
      "skill_bundle" => %{"versions" => @bundle}
    }
  end

  def select(format, offer) do
    api = offer["host_api"]
    legacy_api = if match?(%{"protocol" => "host_api.v1"}, api), do: "host_api.v1"

    %{
      host_api: select(format, api, @api, legacy_api),
      skill_bundle: select(format, offer["skill_bundle"], @bundle, "skill_bundle.v1")
    }
  end

  defp select("etf_v1", %{"versions" => versions}, supported, _) when is_list(versions),
    do: Enum.find(supported, &(&1 in versions))

  defp select("etf_v1", %{"versions" => _}, _, _), do: nil
  defp select(_, _, _, legacy), do: legacy

  def reply("json_v2", _selected), do: %{}

  def reply("etf_v1", selected),
    do: %{
      "selected" => %{"host_api" => selected.host_api, "skill_bundle" => selected.skill_bundle}
    }

  def accept(format, reply) when format in ["json_v2", "etf_v1"] and is_map(reply) do
    with %{} = selected <- Map.get(reply, "selected", %{}),
         api = Map.get(selected, "host_api", "host_api.v1"),
         bundle = Map.get(selected, "skill_bundle", "skill_bundle.v1"),
         true <- allowed?(format, api, @api),
         true <- allowed?(format, bundle, @bundle) do
      {:ok, %{host_api: api, skill_bundle: bundle}}
    else
      _ -> {:error, :invalid_protocol_selection}
    end
  end

  defp allowed?(_format, nil, _supported), do: true
  defp allowed?("etf_v1", version, supported), do: version in supported
  defp allowed?("json_v2", version, [_v2, v1]), do: version == v1
end
