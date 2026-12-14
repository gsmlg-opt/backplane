defmodule Backplane.McpProtocol.ToolNamesTest do
  use ExUnit.Case, async: true

  alias Backplane.McpProtocol.ToolNames

  test "preserves canonical names and avoids discovery on unambiguous calls" do
    tools = [%{"name" => "host_agent::list_plugins", "description" => "unchanged"}]
    no_discovery = fn -> flunk("unexpected discovery") end

    assert ToolNames.advertise(tools, false) == tools

    assert [%{"name" => "host_agent__list_plugins", "description" => "unchanged"}] =
             ToolNames.advertise(tools, true)

    assert {:ok, "host_agent::list_plugins"} =
             ToolNames.canonical("host_agent__list_plugins", true, no_discovery)

    assert {:ok, "host_agent__list_plugins"} =
             ToolNames.canonical("host_agent__list_plugins", false, no_discovery)

    assert {:ok, "a::b__c"} = ToolNames.canonical("a::b__c", true, no_discovery)
  end

  test "uses visible names for nested separators and rejects collisions including overlapping underscores" do
    for {left, right, wire} <- [
          {"a::b__c", "a__b::c", "a__b__c"},
          {"a_::b", "a::_b", "a___b"},
          {"a::b::c", "a::b__c", "a__b__c"}
        ] do
      tools = [%{name: left}, %{name: right}, %{name: "day::now"}]
      assert [%{name: "day__now"}] = ToolNames.advertise(tools, true)
      assert :error = ToolNames.canonical(wire, true, fn -> tools end)
      assert {:ok, ^left} = ToolNames.canonical(wire, true, fn -> [hd(tools)] end)
      assert :error = ToolNames.canonical(wire, true, fn -> [] end)
    end
  end
end
