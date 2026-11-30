defmodule Backplane.Skills.AgentManage.HostStatusReport do
  @moduledoc false

  @mcp_states ~w(connecting discovering initializing ready failed unavailable)

  def normalize(payload) do
    %{plugins: plugins(payload["plugins"]), mcp: mcp(payload["mcp"])}
    |> Map.reject(fn {_key, report} -> is_nil(report) end)
  end

  defp plugins(rows) when is_list(rows) and length(rows) <= 100 do
    if Enum.all?(rows, &plugin?/1) do
      Enum.map(rows, &Map.take(&1, ~w(plugin runtime installed valid)))
    end
  end

  defp plugins(_), do: nil

  defp plugin?(%{"plugin" => plugin, "runtime" => runtime} = row) do
    identifier?(plugin) and identifier?(runtime) and
      Enum.all?(Map.take(row, ~w(installed valid)), fn {_key, value} -> is_boolean(value) end)
  end

  defp plugin?(_), do: false

  defp mcp(%{"native" => native, "servers" => servers, "truncated" => truncated})
       when is_list(native) and length(native) <= 100 and is_list(servers) and
              length(servers) <= 100 and is_boolean(truncated) do
    if Enum.all?(native, &identifier?/1) and Enum.all?(servers, &server?/1) do
      %{
        "native" => native,
        "servers" => Enum.map(servers, &Map.take(&1, ~w(prefix status))),
        "truncated" => truncated
      }
    end
  end

  defp mcp(_), do: nil

  defp server?(%{"prefix" => prefix, "status" => status}),
    do: identifier?(prefix) and status in @mcp_states

  defp server?(_), do: false

  defp identifier?(value),
    do:
      is_binary(value) and byte_size(value) in 1..255 and
        String.match?(value, ~r/\A[a-zA-Z0-9_.-]+\z/)
end
