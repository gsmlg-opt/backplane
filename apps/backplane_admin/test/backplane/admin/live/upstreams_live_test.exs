defmodule Backplane.Admin.UpstreamsLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Proxy.{Pool, Upstreams}

  setup do
    clear_pool()
    on_exit(&clear_pool/0)
    :ok
  end

  test "renders upstreams page", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/mcp/upstreams")

    assert html =~ "Upstream MCP Servers"
  end

  test "shows upstream identity, enablement and connection fields in separate columns", %{
    conn: conn
  } do
    {:ok, _upstream} = create_upstream(%{name: "paused-upstream", enabled: false})
    {:ok, _view, html} = live(conn, "/mcp/upstreams")
    tree = Floki.parse_fragment!(html)

    row =
      tree
      |> Floki.find("#upstream-mcp-grid tbody tr")
      |> Enum.find(
        &(Floki.find(&1, "td:first-child") |> Floki.text() |> String.trim() == "paused-upstream")
      )

    cells = Floki.find(row, "td")

    assert cells |> Enum.at(0) |> Floki.text() |> String.trim() == "paused-upstream"
    assert cells |> Enum.at(1) |> Floki.text() |> String.trim() == "Disabled"
    assert cells |> Enum.at(4) |> Floki.text() |> String.trim() == "http://127.0.0.1:4200/mcp"
    assert cells |> Enum.at(5) |> Floki.text() |> String.trim() == "—"
    assert Floki.attribute(Enum.at(cells, 1), "data-grid-value") == ["false"]
  end

  test "binds an upstream to a host MCP service without a gateway URL", %{conn: conn} do
    {:ok, host} = Backplane.Skills.Hosts.create_agent(%{name: "mcp-test-host"})

    {:ok, service} =
      Backplane.LLM.HostServices.create(%{
        host_id: host.id,
        name: "Local tools",
        endpoints: %{"mcp" => "http://localhost:8080/tools"}
      })

    {:ok, other} =
      Backplane.LLM.HostServices.create(%{
        host_id: host.id,
        name: "LLM only",
        endpoints: %{"openai_responses" => "http://localhost:8080/responses"}
      })

    {:ok, view, _} = live(conn, "/mcp/upstreams/new")

    assert has_element?(
             view,
             "#upstream-host-service option[value='#{service.id}']",
             "Local tools (mcp-test-host)"
           )

    refute has_element?(view, "#upstream-host-service option[value='#{other.id}']")
    params = valid_form_params(%{"host_service_id" => service.id}) |> Map.delete("url")
    render_change(view, "validate", %{"mcp_upstream" => params})
    refute has_element?(view, "#upstream-url")
    render_submit(view, "save", %{"mcp_upstream" => params})
    assert_patch(view, "/mcp/upstreams")
    upstream = Upstreams.get_by_name("form-upstream")
    assert upstream.host_service_id == service.id
    assert is_nil(upstream.url)
    assert {:error, changeset} = Backplane.LLM.HostServices.delete(service)
    assert changeset.errors[:id]
    assert {:error, host_error} = Backplane.Skills.Hosts.delete_agent(host)
    assert host_error.errors[:id]
    assert Backplane.Skills.Hosts.get_host(host.id)
    {:ok, view, _} = live(conn, "/mcp/upstreams/#{upstream.id}/edit")
    assert has_element?(view, "#upstream-host-service option[value='#{service.id}'][selected]")
    render_change(view, "validate", %{"mcp_upstream" => Map.put(params, "host_service_id", "")})
    assert has_element?(view, "#upstream-url")
  end

  test "renders new upstream form", %{conn: conn} do
    {:ok, view, html} = live(conn, "/mcp/upstreams/new")

    assert html =~ "New Upstream"
    assert html =~ "mcp_upstream[name]"
    assert has_element?(view, "#upstream-protocol-version[name='mcp_upstream[protocol_version]']")

    assert has_element?(
             view,
             "#upstream-protocol-version option[value='2025-11-25'][selected]",
             "2025-11-25 (legacy default)"
           )

    assert has_element?(
             view,
             "#upstream-protocol-version option[value='2026-07-28']",
             "2026-07-28 (strict modern)"
           )

    assert has_element?(
             view,
             "#upstream-protocol-version option[value='auto']",
             "Auto (modern discovery, classified legacy fallback)"
           )
  end

  test "persists a strict modern preference and restores it when editing", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/mcp/upstreams/new")

    render_submit(view, "save", %{
      "mcp_upstream" =>
        valid_form_params(%{
          "name" => "strict-modern",
          "prefix" => "strictmodern",
          "protocol_version" => "2026-07-28"
        })
    })

    assert_patch(view, "/mcp/upstreams")
    persisted = Upstreams.get_by_name("strict-modern")
    assert [%{action: "upstream.create"}] = Backplane.Admin.Audit.list(%{target_id: persisted.id})
    assert Map.has_key?(persisted, :protocol_version)
    assert persisted.protocol_version == "2026-07-28"

    {:ok, edit_view, _html} = live(conn, "/mcp/upstreams/#{persisted.id}/edit")

    assert has_element?(
             edit_view,
             "#upstream-protocol-version option[value='2026-07-28'][selected]"
           )
  end

  test "persists automatic protocol discovery", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/mcp/upstreams/new")

    render_submit(view, "save", %{
      "mcp_upstream" =>
        valid_form_params(%{
          "name" => "automatic-protocol",
          "prefix" => "automaticprotocol",
          "protocol_version" => "auto"
        })
    })

    assert_patch(view, "/mcp/upstreams")
    persisted = Upstreams.get_by_name("automatic-protocol")
    assert Map.has_key?(persisted, :protocol_version)
    assert persisted.protocol_version == "auto"
  end

  test "rejects an unknown protocol preference", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/mcp/upstreams/new")

    html =
      render_submit(view, "save", %{
        "mcp_upstream" =>
          valid_form_params(%{
            "name" => "unknown-protocol",
            "prefix" => "unknownprotocol",
            "protocol_version" => "latest"
          })
      })

    assert html =~ "is invalid"
    assert Upstreams.get_by_name("unknown-protocol") == nil
  end

  test "toggles an upstream enabled state", %{conn: conn} do
    {bandit, port} = start_mock_server()
    on_exit(fn -> stop_bandit(bandit) end)

    {:ok, upstream} =
      create_upstream(%{
        enabled: true,
        name: "toggle-upstream",
        prefix: "toggle",
        url: "http://127.0.0.1:#{port}/mcp"
      })

    {:ok, view, _html} = live(conn, "/mcp/upstreams")

    assert has_element?(
             view,
             ~s(#upstream-mcp-grid [data-grid-toolbar] a[href="/mcp/upstreams/new"])
           )

    view
    |> element("[phx-click='toggle'][phx-value-id='#{upstream.id}']")
    |> render_click()

    refute Upstreams.get!(upstream.id).enabled

    view
    |> element("[phx-click='toggle'][phx-value-id='#{upstream.id}']")
    |> render_click()

    assert Upstreams.get!(upstream.id).enabled
  end

  test "connect action starts the upstream runtime", %{conn: conn} do
    {bandit, port} = start_mock_server()
    on_exit(fn -> stop_bandit(bandit) end)

    {:ok, upstream} =
      create_upstream(%{
        name: "connect-upstream",
        prefix: "connect",
        url: "http://127.0.0.1:#{port}/mcp"
      })

    {:ok, view, _html} = live(conn, "/mcp/upstreams")

    view
    |> element("[phx-click='connect'][phx-value-id='#{upstream.id}']")
    |> render_click()

    assert eventually(fn ->
             Enum.any?(Pool.list_upstreams(), &(&1.name == "connect-upstream"))
           end)
  end

  test "renders configured and negotiated protocol status without credential references", %{
    conn: conn
  } do
    {bandit, port} = start_mock_server(:modern)
    on_exit(fn -> stop_bandit(bandit) end)

    {:ok, upstream} =
      create_upstream(%{
        name: "status-upstream",
        prefix: "statusupstream",
        protocol_version: "2026-07-28",
        credential: "internal-credential-reference",
        url: "http://127.0.0.1:#{port}/mcp"
      })

    {:ok, view, _html} = live(conn, "/mcp/upstreams")

    view
    |> element("[phx-click='connect'][phx-value-id='#{upstream.id}']")
    |> render_click()

    assert eventually(fn ->
             Enum.any?(Pool.list_upstreams(), fn status ->
               status.name == "status-upstream" and
                 Map.get(status, :protocol_preference) == "2026-07-28" and
                 Map.get(status, :negotiation_status) == :ready
             end)
           end)

    html = render(view)

    assert status_details(html, upstream.id) == %{
             "Status" => "Connected",
             "Preference" => "2026-07-28",
             "Negotiated" => "2026-07-28",
             "Era" => "Modern",
             "Negotiation" => "Ready"
           }

    tree = Floki.parse_fragment!(html)

    [enabled_options, transport_options, status_options] =
      Floki.attribute(tree, "#upstream-mcp-grid th[data-filter-options]", "data-filter-options")

    assert Enum.map(JSON.decode!(enabled_options), & &1["value"]) == ["true", "false"]
    assert Enum.map(JSON.decode!(transport_options), & &1["value"]) == ["http", "stdio"]
    assert %{"label" => "Disconnected", "value" => "disconnected"} in JSON.decode!(status_options)

    assert has_element?(
             view,
             "#upstream-status-trigger-#{upstream.id} [data-grid-value='connected']"
           )

    popover_id = "upstream-status-#{upstream.id}"
    assert [trigger] = Floki.find(tree, "#upstream-status-trigger-#{upstream.id}")
    assert Floki.attribute(trigger, "command") == ["show-popover"]
    assert Floki.attribute(trigger, "commandfor") == [popover_id]
    assert Floki.attribute(trigger, "interestfor") == [popover_id]
    assert Floki.text(trigger) |> String.trim() == "Connected"
    assert [_popover] = Floki.find(tree, "##{popover_id}[popover]")
    refute html =~ "internal-credential-reference"
  end

  test "does not render an unknown negotiated protocol version", %{conn: conn} do
    {view, runtime_pid} = start_status_runtime(conn, "unknown-version")

    :sys.replace_state(runtime_pid, fn state ->
      %{state | negotiated_version: "2099-01-01"}
    end)

    send(view.pid, {:reloaded, %{}})
    html = render(view)

    refute html =~ "2099-01-01"
    details = status_details(html, Upstreams.get_by_name("status-unknown-version").id)
    refute Map.has_key?(details, "Negotiated")
    refute details["Negotiation"] == "Ready"
  end

  test "does not render a non-string negotiated protocol value", %{conn: conn} do
    {view, runtime_pid} = start_status_runtime(conn, "non-string-version")

    :sys.replace_state(runtime_pid, fn state ->
      %{state | negotiated_version: %{"unsafe" => "value"}}
    end)

    send(view.pid, {:reloaded, %{}})
    html = render(view)

    refute html =~ "unsafe"
    details = status_details(html, Upstreams.get_by_name("status-non-string-version").id)
    refute Map.has_key?(details, "Negotiated")
    refute details["Negotiation"] == "Ready"
  end

  test "delete action stops the upstream runtime", %{conn: conn} do
    {bandit, port} = start_mock_server()
    on_exit(fn -> stop_bandit(bandit) end)

    {:ok, upstream} =
      create_upstream(%{
        name: "delete-upstream",
        prefix: "delete",
        url: "http://127.0.0.1:#{port}/mcp"
      })

    {:ok, view, _html} = live(conn, "/mcp/upstreams")

    view
    |> element("[phx-click='connect'][phx-value-id='#{upstream.id}']")
    |> render_click()

    assert eventually(fn ->
             Enum.any?(Pool.list_upstreams(), &(&1.name == "delete-upstream"))
           end)

    view
    |> element("[phx-click='delete'][phx-value-id='#{upstream.id}']")
    |> render_click()

    assert eventually(fn ->
             Enum.all?(Pool.list_upstreams(), &(&1.name != "delete-upstream"))
           end)
  end

  defp create_upstream(attrs) do
    defaults = %{
      name: "test-upstream",
      prefix: "testup",
      transport: "http",
      url: "http://127.0.0.1:4200/mcp",
      headers: %{},
      enabled: true
    }

    Upstreams.create(Map.merge(defaults, attrs))
  end

  defp valid_form_params(overrides) do
    Map.merge(
      %{
        "name" => "form-upstream",
        "prefix" => "formupstream",
        "transport" => "http",
        "url" => "http://127.0.0.1:4200/mcp",
        "auth_scheme" => "none",
        "credential" => "",
        "timeout_ms" => "30000",
        "refresh_interval_ms" => "300000",
        "headers" => "",
        "args" => ""
      },
      overrides
    )
  end

  defp start_status_runtime(conn, suffix) do
    {bandit, port} = start_mock_server()
    on_exit(fn -> stop_bandit(bandit) end)

    name = "status-#{suffix}"

    {:ok, upstream} =
      create_upstream(%{
        name: name,
        prefix: "status#{System.unique_integer([:positive])}",
        protocol_version: "2025-11-25",
        url: "http://127.0.0.1:#{port}/mcp"
      })

    {:ok, view, _html} = live(conn, "/mcp/upstreams")

    view
    |> element("[phx-click='connect'][phx-value-id='#{upstream.id}']")
    |> render_click()

    assert eventually(fn ->
             Enum.any?(Pool.list_upstreams(), fn status ->
               status.name == name and Map.get(status, :negotiation_status) == :ready
             end)
           end)

    {runtime_pid, _status} =
      Enum.find(Pool.list_upstream_pids(), fn {_pid, status} -> status.name == name end)

    {view, runtime_pid}
  end

  defp status_details(html, upstream_id) do
    [details] =
      html
      |> Floki.parse_fragment!()
      |> Floki.find("#upstream-status-#{upstream_id} dl")

    details
    |> Floki.children(include_text: false)
    |> Enum.map(&(&1 |> Floki.text() |> String.trim()))
    |> Enum.chunk_every(2)
    |> Map.new(fn [term, value] -> {term, value} end)
  end

  defp clear_pool do
    Pool
    |> DynamicSupervisor.which_children()
    |> Enum.each(fn {_, pid, _, _} ->
      if is_pid(pid), do: DynamicSupervisor.terminate_child(Pool, pid)
    end)
  end

  defp eventually(fun, attempts \\ 10)

  defp eventually(fun, attempts) when attempts > 0 do
    if fun.() do
      true
    else
      Process.sleep(100)
      eventually(fun, attempts - 1)
    end
  end

  defp eventually(_fun, 0), do: false

  defp start_mock_server(mode \\ :legacy) do
    {:ok, bandit} =
      Gaoxy.HTTP.start_link(
        plug: {Backplane.Test.MockMcpPlug, mode: mode},
        port: 0,
        ip: {127, 0, 0, 1}
      )

    %{local: {:ok, {_ip, port}}} = Gaoxy.info(bandit, :http)
    {bandit, port}
  end

  defp stop_bandit(bandit) do
    if Process.alive?(bandit) do
      Gaoxy.stop(bandit)
    end
  catch
    :exit, _ -> :ok
  end
end
