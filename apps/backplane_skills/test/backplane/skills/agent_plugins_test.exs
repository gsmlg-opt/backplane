defmodule Backplane.Skills.AgentPluginsTest do
  use ExUnit.Case, async: false

  alias Backplane.Skills.AgentPlugins

  setup do
    previous = Application.get_env(:backplane_skills, :host_agent_plugin_http_options)

    Application.put_env(:backplane_skills, :host_agent_plugin_http_options,
      adapter: {HTTP.Test, __MODULE__}
    )

    on_exit(fn ->
      if previous do
        Application.put_env(:backplane_skills, :host_agent_plugin_http_options, previous)
      else
        Application.delete_env(:backplane_skills, :host_agent_plugin_http_options)
      end
    end)

    :ok
  end

  test "packaged plugins list all memory runtimes" do
    assert [%{"plugin" => "memory", "runtimes" => runtimes}] = AgentPlugins.packaged_plugins()
    assert runtimes == ~w(claude_code codex cursor hermes openclaw)
  end

  test "builds endpoint from reported host-agent config" do
    entry = entry(%{"agent" => %{"http_bind" => "0.0.0.0", "http_port" => 4333}})

    assert AgentPlugins.endpoint(entry) == {:ok, "http://198.51.100.9:4333/memory/codex/mcp"}
  end

  test "lists plugin status through host-agent local MCP" do
    HTTP.Test.stub(__MODULE__, fn _request ->
      HTTP.Test.json(mcp_result(%{"plugins" => [plugin_status("hermes", true)]}))
    end)

    assert {:ok, [%{"plugin" => "memory", "runtime" => "hermes", "installed" => true}]} =
             AgentPlugins.list(entry())
  end

  test "memory integration preserves an explicit false and never reroutes an online host" do
    HTTP.Test.stub(__MODULE__, fn request ->
      rpc = request.body |> IO.iodata_to_binary() |> Formata.JSON.decode!()
      assert rpc["params"]["arguments"]["force"] == false
      HTTP.Test.json(mcp_result(plugin_status("hermes", false)))
    end)

    params = %{"plugin" => "memory", "runtime" => "hermes", "force" => false}
    assert {:ok, _} = AgentPlugins.install(entry(), params)

    assert {:error, :not_connected} =
             AgentPlugins.install(Map.put(entry(), :status, :online), params)
  end

  test "installs and removes plugin through host-agent local MCP" do
    HTTP.Test.stub(__MODULE__, fn request ->
      rpc = request.body |> IO.iodata_to_binary() |> Formata.JSON.decode!()
      args = rpc["params"]["arguments"]

      HTTP.Test.json(mcp_result(plugin_status(args["runtime"], false)))
    end)

    assert {:ok, %{"plugin" => "memory", "runtime" => "openclaw"}} =
             AgentPlugins.install(entry(), %{"plugin" => "memory", "runtime" => "openclaw"})

    assert {:ok, %{"plugin" => "memory", "runtime" => "hermes"}} =
             AgentPlugins.remove(entry(), %{"plugin" => "memory", "runtime" => "hermes"})
  end

  defp entry(config \\ %{}) do
    %{
      host: %{id: "host-1", name: "codex"},
      connect_ip: "198.51.100.9",
      config: config
    }
  end

  defp plugin_status(runtime, installed) do
    %{
      "plugin" => "memory",
      "runtime" => runtime,
      "name" => "backplane-memory",
      "installed" => installed,
      "valid" => installed,
      "target_path" => "/tmp/backplane-memory"
    }
  end

  defp mcp_result(result) do
    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "result" => %{
        "content" => [%{"type" => "text", "text" => Formata.JSON.encode!(result)}],
        "isError" => false
      }
    }
  end
end
