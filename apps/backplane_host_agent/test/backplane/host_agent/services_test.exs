defmodule Backplane.HostAgent.ServicesTest do
  use ExUnit.Case, async: false

  alias Backplane.HostAgent.{AgentChannel, MemoryProxy, Services}
  alias Backplane.HostAgent.Services.Day, as: DayService
  alias Backplane.HostAgent.Services.Math, as: MathService
  alias Backplane.HostAgent.Services.Plugins, as: PluginsService

  @moduletag :tmp_dir

  setup do
    MemoryProxy.set_channel(nil)

    on_exit(fn ->
      Application.delete_env(:backplane_host_agent, :local_services)
      Application.delete_env(:backplane_host_agent, :home_dir)
      MemoryProxy.set_channel(nil)
    end)

    :ok
  end

  test "memory tools are not served by a local service" do
    assert :error = Services.resolve("memory::search")
  end

  test "every plugins tool declares an object inputSchema" do
    for tool <- PluginsService.tools() do
      assert %{"type" => "object"} = tool["inputSchema"], "#{tool["name"]} lacks inputSchema"
    end
  end

  test "resolve returns day and math local services" do
    assert {:ok, DayService, "now"} = Services.resolve("day::now")
    assert {:ok, MathService, "evaluate"} = Services.resolve("math::evaluate")
  end

  test "resolve returns host-agent plugin service" do
    assert {:ok, PluginsService, "install_plugin"} =
             Services.resolve("host_agent::install_plugin")
  end

  test "resolve returns error for unknown prefix" do
    assert :error = Services.resolve("unknown::tool")
  end

  test "resolve returns error for names without namespace separator" do
    assert :error = Services.resolve("recall")
  end

  test "plugin service exposes install tools and installs a plugin", %{tmp_dir: tmp_dir} do
    source_root = plugin_source_root!(tmp_dir)
    home_dir = Path.join(tmp_dir, "home")

    Application.put_env(:backplane_host_agent, :plugin_source_root, source_root)
    Application.put_env(:backplane_host_agent, :home_dir, home_dir)

    tool_names = Enum.map(PluginsService.tools(), & &1["name"])
    assert "host_agent::list_plugins" in tool_names
    assert "host_agent::install_plugin" in tool_names
    assert "host_agent::repair_plugin" in tool_names
    assert "host_agent::remove_plugin" in tool_names

    install = Enum.find(PluginsService.tools(), &(&1["name"] == "host_agent::install_plugin"))

    assert install["inputSchema"]["properties"]["runtime"]["enum"] ==
             ~w(claude_code codex cursor hermes openclaw)

    assert {:ok, %{"installed" => true, "valid" => true, "target_path" => target}} =
             PluginsService.call(
               "install_plugin",
               %{"plugin" => "memory", "runtime" => "hermes"},
               %{}
             )

    assert target == Path.join([home_dir, ".hermes", "plugins", "backplane-memory"])
    assert File.exists?(Path.join(target, "plugin.yaml"))

    File.rm!(Path.join(target, "delivery.py"))
    File.write!(Path.join(target, "custom.txt"), "keep")

    assert {:error, {:already_installed, ^target}} =
             PluginsService.call(
               "install_plugin",
               %{"plugin" => "memory", "runtime" => "hermes", "force" => false},
               %{}
             )

    refute File.exists?(Path.join(target, "delivery.py"))

    assert %{"call_id" => "repair", "ok" => true, "result" => %{"valid" => true}} =
             AgentChannel.plugin_call_result(%{
               "call_id" => "repair",
               "name" => "host_agent::repair_plugin",
               "arguments" => %{"plugin" => "memory", "runtime" => "hermes"}
             })

    assert File.read!(Path.join(target, "custom.txt")) == "keep"
    assert File.regular?(Path.join(target, "delivery.py"))

    assert {:ok, %{"installed" => false, "valid" => false, "target_path" => ^target}} =
             PluginsService.call(
               "remove_plugin",
               %{"plugin" => "memory", "runtime" => "hermes"},
               %{}
             )

    refute File.exists?(target)
  end

  test "day service exposes prefixed tool descriptors" do
    tool_names = Enum.map(DayService.tools(), & &1["name"])

    assert tool_names == ["day::now", "day::format", "day::parse", "day::diff"]

    parse_tool = Enum.find(DayService.tools(), &(&1["name"] == "day::parse"))
    assert parse_tool["inputSchema"]["required"] == ["input"]
  end

  test "day service call supports now, parse, format, and diff" do
    assert {:ok, %{iso: iso, timezone: "Etc/UTC", unix: unix}} =
             DayService.call("now", %{}, %{})

    assert is_binary(iso)
    assert is_integer(unix)

    assert {:ok, %{iso: "2026-07-06T00:00:00Z", unix: _}} =
             DayService.call("parse", %{"input" => "2026-07-06T00:00:00Z"}, %{})

    assert {:ok, %{formatted: "2026-07-06"}} =
             DayService.call(
               "format",
               %{"datetime" => "2026-07-06T10:11:12Z", "format" => "YYYY-MM-DD"},
               %{}
             )

    assert {:ok, %{diff: 2, unit: "day"}} =
             DayService.call(
               "diff",
               %{"from" => "2026-07-06T00:00:00Z", "to" => "2026-07-08T00:00:00Z"},
               %{}
             )
  end

  test "day service returns errors for invalid args" do
    assert {:error, _reason} = DayService.call("parse", %{}, %{})
  end

  test "math service exposes prefixed tool descriptors" do
    assert [%{"name" => "math::evaluate", "inputSchema" => schema}] = MathService.tools()
    assert schema["oneOf"] == [%{"required" => ["expr"]}, %{"required" => ["ast"]}]
  end

  test "math service evaluates infix expressions and JSON ASTs" do
    assert {:ok, %{"value" => 14, "ast" => %{"num" => 14}, "latex" => "14", "text" => "14"}} =
             MathService.call("evaluate", %{"expr" => "2 * (3 + 4)"}, %{})

    assert {:ok, %{"value" => 3}} =
             MathService.call(
               "evaluate",
               %{
                 "ast" => %{"op" => "+", "args" => [%{"var" => "x"}, %{"num" => 1}]},
                 "vars" => %{"x" => 2}
               },
               %{}
             )
  end

  test "math service returns errors for invalid args" do
    assert {:error, {:bad_request, :missing_expression}} =
             MathService.call("evaluate", %{}, %{})
  end

  defp plugin_source_root!(tmp_dir) do
    source_root = Path.join(tmp_dir, "plugins")
    hermes = Path.join(source_root, "hermes")
    File.mkdir_p!(hermes)
    File.write!(Path.join(hermes, "README.md"), "Backplane Hermes\n")
    File.write!(Path.join(hermes, "plugin.yaml"), "name: backplane-memory\n")
    File.write!(Path.join(hermes, "__init__.py"), "# hermes\n")

    for file <- ~w(capture.py context.py delivery.py),
        do: File.write!(Path.join(hermes, file), "# hermes helper\n")

    File.mkdir_p!(Path.join(source_root, "shared"))
    File.write!(Path.join(source_root, "shared/INSTRUCTIONS.md"), "Shared instructions\n")

    openclaw = Path.join(source_root, "openclaw")
    File.mkdir_p!(openclaw)
    File.write!(Path.join(openclaw, "README.md"), "Backplane OpenClaw\n")
    File.write!(Path.join(openclaw, "package.json"), ~s({"name":"backplane-memory"}))
    File.write!(Path.join(openclaw, "openclaw.plugin.json"), ~s({"id":"backplane-memory"}))
    File.write!(Path.join(openclaw, "plugin.mjs"), "export default {};\n")
    File.write!(Path.join(openclaw, "plugin.yaml"), "name: openclaw\n")

    source_root
  end
end
