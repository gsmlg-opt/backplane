defmodule Backplane.McpProtocol.ToolNames do
  @moduledoc """
  Presents namespaced MCP tools to clients that disallow colons.
  Only the wire name changes. Registry names and tool arguments stay intact.
  """

  @spec display(String.t(), boolean()) :: String.t()
  def display(text, true), do: String.replace(text, "::", "__")
  def display(text, false), do: text

  @doc "Omit ambiguous aliases instead of advertising a name that could route to two tools."
  @spec advertise([map()], boolean()) :: [map()]
  def advertise(tools, false), do: tools

  def advertise(tools, true) do
    renamed = Enum.map(tools, &rename/1)
    counts = Enum.frequencies_by(renamed, &name/1)
    Enum.filter(renamed, &(counts[name(&1)] == 1))
  end

  @doc "Resolve a wire name before authorization, retaining canonical calls from existing clients."
  @spec canonical(String.t(), boolean(), (-> [map()])) :: {:ok, String.t()} | :error
  def canonical(name, false, _tools), do: {:ok, name}

  def canonical(name, true, tools) do
    # A single unambiguous separator needs no network discovery on the Host Agent.
    # Repeated or overlapping separators can also be literal underscores.
    cond do
      String.contains?(name, "::") ->
        {:ok, name}

      String.contains?(name, "___") ->
        lookup(name, tools.())

      true ->
        case String.split(name, "__", parts: 3) do
          [prefix, tool] -> {:ok, prefix <> "::" <> tool}
          [_] -> {:ok, name}
          _ -> lookup(name, tools.())
        end
    end
  end

  defp lookup(wire, tools) do
    case Enum.filter(tools, &(display(name(&1), true) == wire)) do
      [tool] -> {:ok, name(tool)}
      _ -> :error
    end
  end

  defp rename(%{name: name} = tool), do: %{tool | name: display(name, true)}
  defp rename(%{"name" => name} = tool), do: %{tool | "name" => display(name, true)}
  defp name(%{name: name}), do: name
  defp name(%{"name" => name}), do: name
end
