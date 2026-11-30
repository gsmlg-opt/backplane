defmodule Backplane.HostAgent.ConfiguredMCPTest do
  use ExUnit.Case, async: true

  alias Backplane.HostAgent.ConfiguredMCP

  defmodule ReportSource do
    use GenServer

    def start_link(count), do: GenServer.start_link(__MODULE__, count)

    @impl true
    def init(count), do: {:ok, count}

    @impl true
    def handle_call(:snapshot, _from, count) do
      clients =
        Map.new(1..count, fn index ->
          prefix = index |> Integer.to_string() |> String.pad_leading(3, "0")
          {prefix, if(index == 1, do: self())}
        end)

      {:reply, %{native: ["day"], clients: clients}, count}
    end

    def handle_call(:get_protocol_info, _from, count) do
      {:reply, %{negotiation_status: :ready, server_info: %{private: "private peer metadata"}},
       count}
    end
  end

  test "reports registered services and actual negotiation states within the server limit" do
    source = start_supervised!({ReportSource, 101})

    assert %{"native" => ["day"], "servers" => servers, "truncated" => true} =
             ConfiguredMCP.status_report(source)

    assert length(servers) == 100
    assert [first, second | _] = servers
    assert first == %{"prefix" => "001", "status" => "ready"}
    assert second == %{"prefix" => "002", "status" => "unavailable"}
    assert List.last(servers) == %{"prefix" => "100", "status" => "unavailable"}
  end

  test "reports no inventory when the manager cannot be reached" do
    assert ConfiguredMCP.status_report(:missing_configured_mcp_report_source) == nil
  end
end
