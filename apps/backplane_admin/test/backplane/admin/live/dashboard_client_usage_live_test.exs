defmodule Backplane.Admin.DashboardClientUsageLiveTest do
  use Backplane.Admin.LiveCase, async: false

  import Backplane.Admin.Fixtures
  import Backplane.Admin.ObservabilityCase

  test "renders LLM and MCP usage for each registered client", %{conn: conn} do
    {client, _token} = insert_client(name: "usage-client", token: "usage-client-token")

    insert_llm_log(%{
      client_id: client.id,
      requested_model: "gpt-test",
      input_tokens: 1_000,
      cached_tokens: 200,
      output_tokens: 250
    })

    mcp_log = insert_mcp_log(%{client_id: client.id, duration_ms: 40, rpc_method: "tools/call"})
    insert_mcp_tool_call(%{mcp_request_id: mcp_log.event_id, tool_name: "math::add"})

    {:ok, view, html} = live_with_sandbox(conn, "/dashboard/usage/clients")

    assert html =~ "Client Usage"
    assert has_element?(view, ~s(#client-usage-tab-llm.tab-active[aria-selected="true"]), "LLM")
    assert has_element?(view, ~s(#client-usage-tab-mcp[aria-selected="false"]), "MCP")

    assert %{
             "id" => first_mount,
             "rows" => [row],
             "columns" => columns,
             "defaultView" => %{"density" => "compact", "fontSize" => 13}
           } = grid(view, "#client-llm-usage-table")

    assert has_element?(
             view,
             ~s(##{first_mount}[data-page-sizes="[10,20,50,100,200,500,1000]"][data-selected-label="0 selected"])
           )

    assert %{
             "client_name" => "usage-client",
             "model" => "gpt-test",
             "input_tokens" => 1_000,
             "input_tokens_label" => "1,000 / 200 (20.0%)",
             "output_tokens" => 250
           } = row

    refute Map.has_key?(row, "client")
    assert [%{"field" => "client_name", "pin" => "left", "width" => 128} | _] = columns
    refute Map.has_key?(Enum.find(columns, &(&1["field"] == "model")), "width")
    refute Enum.any?(columns, &(&1["field"] == "cached_tokens"))
    assert Enum.any?(columns, &(&1["field"] == "input_tokens" and &1["valueType"] == "number"))

    render_hook(view, "client_usage_grid", %{"id" => first_mount, "type" => "sync"})
    assert %{"id" => ^first_mount} = grid(view, "#client-llm-usage-table")
    refute has_element?(view, "#client-mcp-usage")

    view |> element("#client-usage-tab-mcp") |> render_click()
    assert_patch(view, "/dashboard/usage/clients/mcp?range=today")

    assert has_element?(view, ~s(#client-usage-tab-mcp.tab-active[aria-selected="true"]))

    assert %{"rows" => [%{"client_name" => "usage-client", "tool" => "math::add"}]} =
             grid(view, "#client-mcp-tools-table")

    assert %{
             "rows" => [
               %{
                 "method" => "tools/call",
                 "avg_duration_ms" => 40,
                 "avg_duration_label" => "40 ms"
               }
             ]
           } =
             grid(view, "#client-mcp-rpc-table")

    refute has_element?(view, "#client-llm-usage")
  end

  test "keeps the selected range when switching tabs and lists clients without usage", %{
    conn: conn
  } do
    {active, _token} = insert_client(name: "busy-client", token: "busy-client-token")
    {_idle, _token} = insert_client(name: "idle-client", token: "idle-client-token")
    insert_timed_usage(active, "yesterday", DateTime.add(DateTime.utc_now(), -1, :day))

    {:ok, view, _html} = live_with_sandbox(conn, "/dashboard/usage/clients?range=week")

    assert grid_contains?(view, "#client-llm-usage-table", "yesterday-model")
    assert has_element?(view, "#client-usage-idle", "No LLM usage: idle-client")
    refute has_element?(view, "#client-usage-idle", "busy-client")

    view |> element("#client-usage-tab-mcp") |> render_click()
    assert_patch(view, "/dashboard/usage/clients/mcp?range=week")
    assert has_element?(view, ~s(#client-usage-range a[aria-current="true"]), "Last 7 days")
    assert grid_contains?(view, "#client-mcp-tools-table", "yesterday::tool")
    assert has_element?(view, "#client-usage-idle", "No MCP usage: idle-client")

    path = "/dashboard/usage/clients/mcp?range=today"
    view |> element(~s(#client-usage-range a[href="#{path}"])) |> render_click()
    assert_patch(view, path)
    refute has_element?(view, "#client-mcp-tools-table")
    assert has_element?(view, "#client-mcp-usage", "No MCP usage recorded in this range.")
  end

  test "refresh reads the selected range and updates rows without replacing the grid", %{
    conn: conn
  } do
    {client, _token} = insert_client(name: "refresh-client", token: "refresh-client-token")
    yesterday = DateTime.add(DateTime.utc_now(), -1, :day)
    insert_timed_usage(client, "original", yesterday)
    {:ok, view, _} = live_with_sandbox(conn, "/dashboard/usage/clients?range=week")
    %{"id" => id} = grid(view, "#client-llm-usage-table")

    insert_timed_usage(client, "fresh", yesterday)
    insert_timed_usage(client, "outside-range", DateTime.add(yesterday, -8, :day))

    for {type, request} <- [{"retry", 2}, {"retry", 3}, {"sync", 4}] do
      render_hook(view, "client_usage_grid", %{
        "type" => type,
        "id" => id,
        "instanceId" => "browser",
        "requestId" => request
      })

      assert_push_event(view, "data_grid.update", %{
        id: ^id,
        instanceId: "browser",
        requestId: ^request,
        props: props
      })

      assert Enum.map(props.rows, & &1.model) == ["fresh-model", "original-model"]
      assert props.loading == false
      refute Map.has_key?(props, :query)
      refute Map.has_key?(props, :view)
      assert %{"id" => ^id} = grid(view, "#client-llm-usage-table")
    end

    render_patch(view, "/dashboard/usage/clients/mcp?range=week")

    render_hook(view, "client_usage_grid", %{
      "type" => "retry",
      "id" => id,
      "instanceId" => "browser",
      "requestId" => 5
    })

    refute_push_event(view, "data_grid.update", %{id: ^id})
  end

  test "defaults missing and invalid client ranges to today for LLM and MCP usage", %{
    conn: conn
  } do
    {client, _token} = insert_client(name: "range-client", token: "range-client-token")
    midnight = DateTime.new!(Date.utc_today(), ~T[00:00:00.000000])

    insert_timed_usage(client, "today", midnight)
    insert_timed_usage(client, "yesterday", DateTime.add(midnight, -1, :microsecond))
    insert_timed_usage(client, "future", DateTime.add(DateTime.utc_now(), 3_600, :second))

    {:ok, view, _html} = live_with_sandbox(conn, "/dashboard/usage/clients")

    for path <- ["/dashboard/usage/clients", "/dashboard/usage/clients?range=invalid"] do
      render_patch(view, path)

      assert has_element?(view, ~s(#client-usage-range a[aria-current="true"]), "Today")

      each_usage_table(view, path, fn selector, suffix ->
        assert grid_contains?(view, selector, "today#{suffix}")
        refute grid_contains?(view, selector, "yesterday#{suffix}")
        refute grid_contains?(view, selector, "future#{suffix}")
      end)
    end

    for label <- ["Today", "Yesterday", "Last 7 days", "Last 14 days", "Last 30 days"] do
      assert has_element?(view, "#client-usage-range a", label)
    end

    refute has_element?(view, ~s(input[name="since"]))
    refute has_element?(view, ~s(input[name="until"]))
  end

  test "client presets apply complete UTC days to LLM models, MCP requests and tools", %{
    conn: conn
  } do
    {client, _token} = insert_client(name: "preset-client", token: "preset-client-token")
    today = Date.utc_today()
    midnight = DateTime.new!(today, ~T[00:00:00.000000])
    offsets = [0, 1, 7, 8, 14, 15, 30, 31]

    for offset <- offsets do
      timestamp = DateTime.new!(Date.add(today, -offset), ~T[00:00:00.000000])
      insert_timed_usage(client, "day-#{offset}", timestamp)
    end

    for days <- [1, 7, 14, 30] do
      timestamp =
        today
        |> Date.add(-days)
        |> DateTime.new!(~T[00:00:00.000000])
        |> DateTime.add(-1, :microsecond)

      insert_timed_usage(client, "before-#{days}-day-boundary", timestamp)
    end

    insert_timed_usage(
      client,
      "last-complete-microsecond",
      DateTime.add(midnight, -1, :microsecond)
    )

    {:ok, view, _html} = live_with_sandbox(conn, "/dashboard/usage/clients")

    for {range, days, label} <- [
          {"yesterday", 1, "Yesterday"},
          {"week", 7, "Last 7 days"},
          {"fortnight", 14, "Last 14 days"},
          {"month", 30, "Last 30 days"}
        ] do
      path = "/dashboard/usage/clients?range=#{range}"
      view |> element(~s(#client-usage-range a[href="#{path}"])) |> render_click()
      assert_patch(view, path)

      assert has_element?(view, ~s(#client-usage-range a[aria-current="true"]), label)

      each_usage_table(view, path, fn selector, suffix ->
        assert grid_contains?(view, selector, "last-complete-microsecond#{suffix}")
        refute grid_contains?(view, selector, "before-#{days}-day-boundary#{suffix}")

        for offset <- offsets do
          if offset > 0 and offset <= days do
            assert grid_contains?(view, selector, "day-#{offset}#{suffix}")
          else
            refute grid_contains?(view, selector, "day-#{offset}#{suffix}")
          end
        end
      end)
    end

    path = "/dashboard/usage/clients?range=today"
    view |> element(~s(#client-usage-range a[href="#{path}"])) |> render_click()
    assert_patch(view, path)

    assert has_element?(view, ~s(#client-usage-range a[aria-current="true"]), "Today")

    each_usage_table(view, path, fn selector, suffix ->
      assert grid_contains?(view, selector, "day-0#{suffix}")
      refute grid_contains?(view, selector, "last-complete-microsecond#{suffix}")
    end)
  end

  defp grid_contains?(view, selector, value) do
    Enum.any?(grid(view, selector)["rows"], &(value in Map.values(&1)))
  end

  defp grid(view, selector) do
    [node] =
      view
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.find(selector <> ~s( [phx-hook="DuskmoonDataGrid"]))

    [id] = Floki.attribute(node, "id")
    [snapshot] = Floki.attribute(node, "data-initial")
    Map.put(JSON.decode!(snapshot), "id", id)
  end

  # Runs check on the LLM tab at `path`, then on both MCP tables with the same range,
  # and patches back to `path` so range links keep targeting the LLM tab.
  defp each_usage_table(view, path, check) do
    check.("#client-llm-usage-table", "-model")

    query = URI.parse(path).query || ""
    render_patch(view, "/dashboard/usage/clients/mcp?" <> query)
    check.("#client-mcp-rpc-table", "/method")
    check.("#client-mcp-tools-table", "::tool")

    render_patch(view, path)
  end

  defp insert_timed_usage(client, marker, inserted_at) do
    insert_llm_log(%{
      client_id: client.id,
      requested_model: "#{marker}-model",
      input_tokens: 100,
      output_tokens: 50,
      inserted_at: inserted_at
    })

    mcp_log =
      insert_mcp_log(%{
        client_id: client.id,
        rpc_method: "#{marker}/method",
        inserted_at: inserted_at
      })

    insert_mcp_tool_call(%{
      mcp_request_id: mcp_log.event_id,
      tool_name: "#{marker}::tool",
      inserted_at: inserted_at
    })
  end
end
