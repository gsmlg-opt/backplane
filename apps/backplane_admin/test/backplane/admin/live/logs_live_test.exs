defmodule Backplane.Admin.LogsLiveTest do
  use Backplane.Admin.LiveCase, async: false

  import Backplane.Admin.ObservabilityCase

  import Ecto.Query

  alias Backplane.Audit
  alias Backplane.Clients
  alias Backplane.LLM.UsageAccumulator
  alias Backplane.Memory.Workers.FallbackSweepWorker
  alias Backplane.Repo

  setup do
    clear_observability_logs!()
    :ok
  end

  test "overview renders navigation and live activity panel", %{conn: conn} do
    {:ok, view, html} = live_with_sandbox(conn, "/system/logs")

    assert html =~ "Logs"
    assert html =~ "Browse LLM logs"
    assert html =~ "Browse MCP logs"
    assert html =~ "Live tool activity"
    refute has_element?(view, "nav.mb-6")

    Backplane.PubSubBroadcaster.broadcast_tools_call(:dispatched, %{tool: "baseline::tool"})
    html = render(view)
    assert html =~ "baseline::tool"
    assert html =~ "dispatched"
  end

  test "advanced log search applies UTC bounds and preserves other active conditions", %{
    conn: conn
  } do
    recent = ~U[2026-01-15 12:30:30.000000Z]
    earlier = ~U[2026-01-15 12:29:59.000000Z]

    for inserted_at <- [recent, earlier] do
      insert_llm_log(%{requested_model: "range-model", inserted_at: inserted_at})
      insert_mcp_log(%{rpc_method: "range/method", inserted_at: inserted_at})

      Repo.insert!(%Backplane.Admin.Audit.Event{
        action: "range-action",
        target_type: "fixture",
        inserted_at: inserted_at
      })
    end

    bounds = %{"since" => "2026-01-15T12:30", "until" => "2026-01-15T13:31:00+01:00"}

    for {path, filters, selector} <- [
          {"/system/logs/llm", %{"model" => "range-model"}, "#llm-logs-table"},
          {"/system/logs/mcp", %{"rpc_method" => "range/method"}, "#mcp-logs-table"},
          {"/system/logs/audit", %{"action" => "range-action"}, "#admin-audit-table"}
        ] do
      query = bounds |> Map.merge(filters) |> URI.encode_query()
      {:ok, view, _html} = live_with_sandbox(conn, path <> "?" <> query)

      refute has_element?(view, "#log-filters")
      grid = selector <> "-grid"

      [raw_filters] =
        Floki.attribute(Floki.parse_fragment!(render(view)), grid, "data-filter-values")

      assert JSON.decode!(raw_filters) ==
               Map.put(filters, "time_range", ["2026-01-15T12:30:00Z", "2026-01-15T12:31:00Z"])

      [raw_columns] = Floki.attribute(Floki.parse_fragment!(render(view)), grid, "data-columns")

      assert Enum.any?(
               JSON.decode!(raw_columns),
               &match?(
                 %{
                   "filter_field" => "time_range",
                   "filter_label" => "Time range (UTC)",
                   "filter_operators" => ["range"],
                   "value_type" => "timestamp"
                 },
                 &1
               )
             )

      recent_time = selector <> ~s( local-time[data-datetime^="2026-01-15T12:30:30"])
      earlier_time = selector <> ~s( local-time[data-datetime^="2026-01-15T12:29:59"])
      assert has_element?(view, recent_time)
      refute has_element?(view, earlier_time)

      new_bounds = %{"since" => "2026-01-15T12:29:00Z", "until" => "2026-01-15T12:30:00Z"}

      render_hook(
        view,
        "grid_filter_logs",
        Map.put(filters, "time_range", [new_bounds["since"], new_bounds["until"]])
      )

      assert_patch(view, path <> "?" <> URI.encode_query(Map.merge(new_bounds, filters)))
      assert has_element?(view, earlier_time)
      refute has_element?(view, recent_time)
    end
  end

  test "advanced log conditions filter the persisted window and can be cleared from an empty grid",
       %{conn: conn} do
    matching = insert_llm_log(%{requested_model: "grid-filter-match"})
    other = insert_llm_log(%{requested_model: "grid-filter-other"})
    since = DateTime.add(DateTime.utc_now(), -3_600, :second)
    until = DateTime.add(DateTime.utc_now(), 60, :second)
    bounds = %{"since" => DateTime.to_iso8601(since), "until" => DateTime.to_iso8601(until)}
    times = [since, until] |> Enum.map(&Backplane.Admin.LogsComponents.grid_timestamp/1)
    path = "/system/logs/llm"
    url = path <> "?" <> URI.encode_query(bounds)
    {:ok, view, _html} = live_with_sandbox(conn, url)
    assert_patch(view, url)

    render_hook(view, "grid_filter_logs", %{
      "model" => matching.requested_model,
      "time_range" => times,
      "cursor" => "ignored"
    })

    assert URI.decode_query(URI.parse(assert_patch(view)).query) ==
             Map.put(bounds, "model", matching.requested_model)

    assert has_element?(view, "#llm-logs-table a[href='#{path}/#{matching.id}']")
    refute has_element?(view, "#llm-logs-table a[href='#{path}/#{other.id}']")

    render_hook(view, "grid_filter_logs", %{"model" => "grid-filter-no-matches"})

    assert has_element?(
             view,
             "#llm-logs-table-grid[phx-hook='AdminDataGrid'][data-density='compact']"
           )

    assert has_element?(view, "#llm-logs-table.table-compact.table-font-13")
    refute has_element?(view, "#llm-logs-table tbody tr")

    render_hook(view, "grid_filter_logs", %{})
    assert_patch(view, path)
    assert has_element?(view, "#llm-logs-table a[href='#{path}/#{other.id}']")
  end

  test "MCP log enum selections survive URL navigation and apply across the persisted window", %{
    conn: conn
  } do
    a = insert_mcp_log(%{outcome: "success", auth_kind: "oauth"})
    b = insert_mcp_log(%{outcome: "error", auth_kind: "client_token"})
    other = insert_mcp_log(%{outcome: "success", auth_kind: "open"})
    path = "/system/logs/mcp"
    {:ok, view, _} = live_with_sandbox(conn, path)

    filters = %{"outcome" => ["success", "error"], "auth_kind" => ["oauth", "client_token"]}
    assert_patch(view, path)
    render_hook(view, "grid_filter_logs", filters)
    url = assert_patch(view)
    assert Plug.Conn.Query.decode(URI.parse(url).query) == filters

    {:ok, bookmarked, _} = live_with_sandbox(conn, url)
    assert has_element?(bookmarked, "#mcp-logs-table a[href='#{path}/#{a.id}']")
    assert has_element?(bookmarked, "#mcp-logs-table a[href='#{path}/#{b.id}']")
    refute has_element?(bookmarked, "#mcp-logs-table a[href='#{path}/#{other.id}']")

    render_hook(bookmarked, "grid_filter_logs", %{})
    assert has_element?(bookmarked, "#mcp-logs-table a[href='#{path}/#{other.id}']")
  end

  test "open log bounds survive URL round-trips and invalid grid ranges leave the query intact",
       %{conn: conn} do
    endpoint = ~U[2020-01-01 00:00:00.000000Z]
    past = insert_llm_log(%{inserted_at: DateTime.add(endpoint, -1, :millisecond)})
    boundary = insert_llm_log(%{inserted_at: endpoint})
    future = insert_llm_log(%{inserted_at: DateTime.add(endpoint, 1, :millisecond)})
    path = "/system/logs/llm"
    {:ok, view, _} = live_with_sandbox(conn, path)
    assert_patch(view, path)
    link = &"#llm-logs-table a[href='#{path}/#{&1.id}']"

    render_hook(view, "grid_filter_logs", %{"time_range" => [nil, "2020-01-01T08:00:00+08:00"]})
    upper_url = assert_patch(view)

    assert URI.decode_query(URI.parse(upper_url).query) ==
             %{"since" => "open", "until" => "2020-01-01T00:00:00Z"}

    assert has_element?(view, link.(past))
    assert has_element?(view, link.(boundary))
    refute has_element?(view, link.(future))

    for range <- [
          [nil, nil],
          [nil, "2020-01-01T00:00:00"],
          [nil, "2020-02-30T00:00:00Z"],
          [nil, "2020-01-01T00:00:00.0000Z"],
          ["2020-01-01T00:00:01Z", "2020-01-01T00:00:00Z"]
        ] do
      assert render_hook(view, "grid_filter_logs", %{"time_range" => range}) =~
               "Enter a valid time range"

      assert has_element?(view, link.(past))
      refute has_element?(view, link.(future))
    end

    render_hook(view, "grid_filter_logs", %{"time_range" => ["2020-01-01T00:00:00Z", nil]})

    assert URI.decode_query(URI.parse(assert_patch(view)).query) ==
             %{"since" => "2020-01-01T00:00:00Z", "until" => "open"}

    refute has_element?(view, link.(past))
    assert has_element?(view, link.(boundary))
    assert has_element?(view, link.(future))

    render_patch(view, upper_url)
    assert has_element?(view, link.(past))
    refute has_element?(view, link.(future))

    html = render_patch(view, path <> "?since=open&until=open")
    assert html =~ "Enter a valid time range"
    refute has_element?(view, "#llm-logs-table tbody tr")

    render_hook(view, "grid_filter_logs", %{})
    assert_patch(view, path)
    refute has_element?(view, link.(boundary))
  end

  test "refresh reads new audit entries on the current filtered page", %{conn: conn} do
    for n <- 1..11, do: Backplane.Admin.Audit.record("grid.refresh", "fixture", to_string(n))
    path = "/system/logs/audit?action=grid.refresh&page=2&page_size=10"
    {:ok, view, _} = live_with_sandbox(conn, path)
    assert_patch(view, path)
    assert has_element?(view, "#audit-log-pagination-range", "11–11/11")

    Backplane.Admin.Audit.record("grid.refresh", "fixture", "new")
    Backplane.Admin.Audit.record("grid.other", "fixture", "excluded")
    view |> element("#audit-log-pagination-refresh") |> render_click()

    assert has_element?(view, "#audit-log-pagination-range", "11–12/12")
    assert has_element?(view, "#audit-log-pagination [aria-current=page]", "2")
  end

  test "audit pagination jumps to the last matching page and resets on page size changes", %{
    conn: conn
  } do
    action = "grid.audit.pages"

    for id <- 1..112 do
      Backplane.Admin.Audit.record(action, "fixture", to_string(id))
    end

    Backplane.Admin.Audit.record("grid.audit.other", "fixture", "excluded")

    initial_path = "/system/logs/audit?action=#{action}"
    {:ok, view, _html} = live_with_sandbox(conn, initial_path)
    assert_patch(view, initial_path)
    assert has_element?(view, "#audit-log-pagination .pagination-prev[disabled]")
    assert has_element?(view, "#audit-log-pagination [aria-current='page']", "1")

    render_click(view, "audit-page", %{"current" => "3"})
    query = URI.decode_query(URI.parse(assert_patch(view)).query)

    assert %{"page" => "3", "page_size" => "50", "action" => ^action, "since" => _, "until" => _} =
             query

    assert has_element?(view, "#audit-log-pagination .pagination-next[disabled]")
    assert has_element?(view, "#audit-log-pagination [aria-current='page']", "3")

    assert length(Floki.find(Floki.parse_fragment!(render(view)), "#admin-audit-table tbody tr")) ==
             12

    view |> form("#audit-log-pagination-size", page_size: "1000") |> render_change()
    new_query = URI.decode_query(URI.parse(assert_patch(view)).query)
    assert new_query == Map.merge(query, %{"page" => "1", "page_size" => "1000"})
    assert has_element?(view, "#audit-log-pagination [aria-current='page']", "1")

    assert length(Floki.find(Floki.parse_fragment!(render(view)), "#admin-audit-table tbody tr")) ==
             112
  end

  test "llm detail page uses LogQuery record", %{conn: conn} do
    {:ok, client} =
      Clients.create_client(%{
        name: "LLM log detail client #{System.unique_integer([:positive])}",
        scopes: ["llm::invoke"]
      })

    log =
      insert_llm_log(%{
        client_id: client.id,
        requested_model: "fast",
        resolved_model: "MiniMax-M3",
        provider_name: "minimax",
        outcome: "success",
        input_tokens: 28_885,
        output_tokens: 95,
        total_tokens: 28_980,
        cached_tokens: 4_992,
        error_reason: "token=super-secret"
      })

    filters =
      Backplane.Admin.LogsComponents.parse_llm_filters(%{
        "model" => "fast",
        "since" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -86_400, :second)),
        "until" => DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 86_400, :second))
      })

    assert length(Backplane.LLM.LogQuery.list(filters)) >= 1

    {:ok, _view, detail} = live_with_sandbox(conn, "/system/logs/llm/#{log.id}")
    assert detail =~ "LLM Request Detail"
    assert detail =~ "Client"
    assert detail =~ client.name
    assert detail =~ log.request_id
    assert detail =~ "minimax/MiniMax-M3 (fast)"
    assert detail =~ "28,980 (28,885 input / 4,992 cached / 95 output)"
    assert detail =~ "Copy"
    refute detail =~ "super-secret"
  end

  test "llm log list and detail distinguish Responses WebSocket from HTTP", %{conn: conn} do
    log =
      insert_llm_log(%{
        api_surface: "openai_responses_ws",
        operation: "responses.websocket.handshake",
        status: 101,
        input_tokens: nil,
        output_tokens: nil
      })

    insert_llm_log(%{api_surface: "openai_responses", operation: "responses"})

    {:ok, list, _html} = live_with_sandbox(conn, "/system/logs/llm")
    assert has_element?(list, "#llm-logs-table td", "openai responses (ws)")
    assert has_element?(list, "#llm-logs-table td", "OpenAI Responses")

    {:ok, detail, _html} = live_with_sandbox(conn, "/system/logs/llm/#{log.id}")
    assert has_element?(detail, "dd", "openai responses (ws)")
    assert has_element?(detail, "dd", "- (- input / - output)")
  end

  test "llm detail displays WebSocket close error kind, error code, and sanitized metadata", %{
    conn: conn
  } do
    log =
      insert_llm_log(%{
        api_surface: "openai_responses_ws",
        operation: "responses.websocket.close",
        status: 101,
        outcome: "error",
        error_kind: "timeout",
        error_code: "downstream_pong_timeout",
        error_reason: "downstream_pong_timeout",
        input_tokens: nil,
        output_tokens: nil,
        metadata: %{
          "websocket_close" => %{
            "phase" => "open",
            "initiator" => "gateway",
            "cause" => "downstream_pong_timeout",
            "duration_ms" => 61_200,
            "local_close_code" => 1001,
            "interrupted_responses" => 1
          }
        }
      })

    {:ok, detail, html} = live_with_sandbox(conn, "/system/logs/llm/#{log.id}")
    assert has_element?(detail, "dd", "Responses WS Close")
    assert has_element?(detail, "#llm-detail-error-kind dd", "timeout")
    assert has_element?(detail, "#llm-detail-error-code dd", "downstream_pong_timeout")
    assert html =~ "downstream_pong_timeout"
    assert html =~ "interrupted_responses"
  end

  test "llm list displays client first, provider, and separate formatted token counts", %{
    conn: conn
  } do
    {:ok, client} =
      Clients.create_client(%{
        name: "LLM log list client #{System.unique_integer([:positive])}",
        scopes: ["llm::invoke"]
      })

    insert_llm_log(%{
      client_id: client.id,
      requested_model: "fast",
      resolved_model: "MiniMax-M3",
      provider_name: "minimax",
      outcome: "success",
      input_tokens: 28_885,
      output_tokens: 95,
      total_tokens: 28_980,
      cached_tokens: 4_992
    })

    insert_llm_log(%{
      requested_model: "minimax/MiniMax-M3",
      resolved_model: "MiniMax-M3",
      provider_name: "minimax"
    })

    {:ok, view, html} = live_with_sandbox(conn, "/system/logs/llm")

    assert html =~ "Client"
    assert html =~ client.name
    assert html =~ ~r/<th[^>]*>\s*Client\s*<\/th>.*<th[^>]*>\s*Provider\s*<\/th>/s
    assert html =~ "minimax"

    assert has_element?(
             view,
             "#llm-logs-table td[data-label='Model'] a[data-grid-value=fast]",
             "fast"
           )

    assert has_element?(view, "#llm-logs-table td[data-label='Model'] a", "minimax/MiniMax-M3")
    assert has_element?(view, "#llm-logs-table td[data-label='Resolved model']", "MiniMax-M3")
    refute has_element?(view, "#llm-logs-table td[data-label='Resolved model']", "fast")
    refute html =~ "minimax/MiniMax-M3 (minimax/MiniMax-M3)"
    assert html =~ "Input Tokens"
    assert html =~ "Cached Tokens"
    assert html =~ "Output Tokens"
    assert html =~ ">28,885<"
    assert html =~ ">4,992<"
    assert html =~ ">95<"
  end

  test "llm list shows the source IP in the client cell or its popover", %{conn: conn} do
    {:ok, client} =
      Clients.create_client(%{name: "Log source client", scopes: ["llm::invoke"]})

    named = insert_llm_log(%{client_id: client.id, client_ip: "2001:db8::10"})
    named_without_ip = insert_llm_log(%{client_id: client.id})
    internal = insert_llm_log(%{metadata: %{"client_name" => "[internal]"}})
    insert_llm_log(%{client_ip: "192.0.2.10"})
    insert_llm_log(%{})

    {:ok, view, _html} = live_with_sandbox(conn, "/system/logs/llm")
    cell = "#llm-logs-table td[data-label='Client']"
    popover = "llm-log-client-#{named.id}"

    assert has_element?(view, "#{cell} > span", "192.0.2.10")
    assert has_element?(view, "#{cell} > span", "-")

    assert has_element?(
             view,
             "#{cell} button[command='toggle-popover'][commandfor='#{popover}']",
             client.name
           )

    assert has_element?(view, "##{popover}[popover] dd", client.name)
    assert has_element?(view, "##{popover} dd", "2001:db8::10")
    assert has_element?(view, "#llm-log-client-#{named_without_ip.id} dd", "Unavailable")

    assert has_element?(
             view,
             "#{cell} button[commandfor='llm-log-client-#{internal.id}']",
             "[internal]"
           )
  end

  test "API log menus list their own operations and link to details within the same menu", %{
    conn: conn
  } do
    groups = [
      {"images", "Image Logs", ~w(images/generations images/edits)},
      {"audio", "Audio Logs",
       ~w(audio/speech audio/transcriptions audio.speech audio.transcriptions audio.preview.speech realtime/client_secrets realtime/calls realtime.connection live/sessions live.connection)},
      {"decisions", "Decision Logs", ~w(decisions)},
      {"embeddings", "Embedding Logs", ~w(embeddings)},
      {"llm", "LLM Logs", ~w(responses)}
    ]

    for {_path, _title, operations} <- groups, operation <- operations do
      insert_llm_log(%{operation: operation, requested_model: operation})
    end

    legacy = insert_llm_log(%{requested_model: "legacy-log"})
    legacy |> Ecto.Changeset.change(operation: nil) |> Repo.update!()

    for {section, title, operations} <- groups do
      path = "/system/logs/#{section}"
      {:ok, view, _html} = live_with_sandbox(conn, path)
      assert_patch(view, path)

      assert has_element?(view, "h1", title)

      assert has_element?(
               view,
               ~s(#llm-logs-table-grid[phx-hook="AdminDataGrid"][data-search-label="Search loaded rows"])
             )

      refute has_element?(view, "form[action='#{path}']")

      for {other_section, _, other_operations} <- groups,
          operation <- other_operations do
        assert has_element?(view, "#llm-logs-table td[data-label='Model'] a", operation) ==
                 (other_section == section)
      end

      assert has_element?(view, "#llm-logs-table td[data-label='Model']", "legacy-log") ==
               (section == "llm")

      [detail_path] =
        view
        |> element("#llm-logs-table a", hd(operations))
        |> render()
        |> Floki.parse_fragment!()
        |> Floki.attribute("href")

      assert String.starts_with?(detail_path, path <> "/")
      {:ok, detail, _html} = live_with_sandbox(conn, detail_path)
      assert has_element?(detail, "h1", "LLM Request Detail")
      assert has_element?(detail, "a[href='#{path}']", "Back to")

      [raw_filters] =
        view
        |> render()
        |> Floki.parse_fragment!()
        |> Floki.attribute("#llm-logs-table-grid", "data-filter-values")

      assert %{"time_range" => [since, until]} = JSON.decode!(raw_filters)
      operation = hd(operations)

      render_hook(view, "grid_filter_logs", %{
        "model" => operation,
        "time_range" => [since, until]
      })

      assert %URI{path: ^path, query: new_query} = URI.parse(assert_patch(view))
      assert %{"model" => ^operation, "since" => _, "until" => _} = URI.decode_query(new_query)
      assert has_element?(view, "#llm-logs-table a[href='#{detail_path}']")
    end
  end

  test "paging Audio logs preserves the category filter", %{conn: conn} do
    earlier = DateTime.add(DateTime.utc_now(), -60, :second)

    insert_llm_log(%{
      operation: "realtime.connection",
      requested_model: "older-realtime",
      inserted_at: earlier
    })

    insert_llm_log(%{
      operation: "embeddings",
      requested_model: "older-embedding",
      inserted_at: earlier
    })

    for _ <- 1..Backplane.Admin.LogsComponents.page_size() do
      insert_llm_log(%{operation: "audio.speech", requested_model: "newer-speech"})
    end

    {:ok, view, _html} = live_with_sandbox(conn, "/system/logs/audio")
    model = "#llm-logs-table td[data-label='Model']"

    refute has_element?(view, model, "older-realtime")
    view |> element("#llm-logs-pagination .pagination-next") |> render_click()
    assert has_element?(view, model, "older-realtime")
    refute has_element?(view, model, "older-embedding")
    refute has_element?(view, model, "newer-speech")
  end

  test "llm list and detail display first-content TTFT and generation speed", %{conn: conn} do
    for {output_tokens, duration_ms, expected_rate} <- [
          {95, 2_000, "47.5"},
          {1, 3_000, "0.3"},
          {0, 2_000, "0.0"}
        ] do
      model = "timing-valid-#{output_tokens}"

      log =
        insert_llm_log(%{
          requested_model: model,
          stream: true,
          ttft_ms: 0,
          stream_duration_ms: duration_ms,
          output_tokens: output_tokens,
          metadata: %{"timing" => %{"basis" => "first_content"}}
        })

      {:ok, view, _html} = live_with_sandbox(conn, "/system/logs/llm?model=#{model}")

      assert has_element?(view, "#llm-logs-table th", "TTFT")
      assert has_element?(view, "#llm-logs-table th", "T/S")
      assert has_element?(view, "#llm-logs-table td[data-label='TTFT']", "0 ms")
      assert has_element?(view, "#llm-logs-table td[data-label='T/S']", expected_rate)

      assert has_element?(
               view,
               "#llm-logs-table [tabindex='0'][title*='first generated content'][aria-label^='TTFT:']"
             )

      assert has_element?(
               view,
               "#llm-logs-table [tabindex='0'][title^='Output tokens per second'][aria-label^='T/S:']"
             )

      {:ok, detail, _html} = live_with_sandbox(conn, "/system/logs/llm/#{log.id}")

      assert has_element?(detail, "#llm-detail-ttft dt", "TTFT")
      assert has_element?(detail, "#llm-detail-ttft dd", "0 ms")
      assert has_element?(detail, "#llm-detail-tokens-per-second dt", "T/S")
      assert has_element?(detail, "#llm-detail-tokens-per-second dd", expected_rate)

      assert has_element?(
               detail,
               "#llm-detail-ttft [tabindex='0'][title*='first generated content'][aria-label^='TTFT:']"
             )

      assert has_element?(
               detail,
               "#llm-detail-tokens-per-second [tabindex='0'][title^='Output tokens per second'][aria-label^='T/S:']"
             )
    end
  end

  test "llm list and detail leave unavailable or legacy timings blank", %{conn: conn} do
    valid = %{
      stream: true,
      ttft_ms: 321,
      stream_duration_ms: 2_000,
      output_tokens: 95,
      metadata: %{"timing" => %{"basis" => "first_content"}}
    }

    for {name, overrides, expected_ttft, expected_rate} <- [
          {"legacy", %{metadata: %{}}, "—", "—"},
          {"google-legacy",
           %{
             metadata: %{
               "timing" => %{"first_content_ms" => 321}
             }
           }, "—", "—"},
          {"missing", %{ttft_ms: nil, stream_duration_ms: nil}, "—", "—"},
          {"zero-duration", %{stream_duration_ms: 0}, "321 ms", "—"},
          {"negative-duration", %{stream_duration_ms: -1}, "321 ms", "—"},
          {"missing-output", %{output_tokens: nil}, "321 ms", "—"},
          {"negative-output", %{output_tokens: -1}, "321 ms", "—"},
          {"negative-ttft", %{ttft_ms: -1}, "—", "47.5"},
          {"nonstream", %{stream: false}, "—", "—"}
        ] do
      model = "timing-unavailable-#{name}"

      log =
        valid
        |> Map.merge(overrides)
        |> Map.put(:requested_model, model)
        |> insert_llm_log()

      {:ok, view, _html} = live_with_sandbox(conn, "/system/logs/llm?model=#{model}")

      assert has_element?(view, "#llm-logs-table td[data-label='TTFT']", expected_ttft)
      assert has_element?(view, "#llm-logs-table td[data-label='T/S']", expected_rate)

      {:ok, detail, _html} = live_with_sandbox(conn, "/system/logs/llm/#{log.id}")

      assert has_element?(detail, "#llm-detail-ttft dd", expected_ttft)
      assert has_element?(detail, "#llm-detail-tokens-per-second dd", expected_rate)
    end
  end

  test "llm logs show Google protocol, operation, and real usage observation states", %{
    conn: conn
  } do
    body =
      Formata.JSON.encode!(%{
        "responseId" => "google-log-observation",
        "candidates" => [%{"index" => 0, "finishReason" => "STOP"}],
        "usageMetadata" => %{
          "promptTokenCount" => 8,
          "candidatesTokenCount" => 4,
          "totalTokenCount" => 12
        }
      })

    complete_metadata = google_usage_metadata(body, :eof)
    incomplete_metadata = google_usage_metadata(body, :error)

    complete_log =
      insert_llm_log(%{
        api_surface: "google_generate_content",
        operation: "generate",
        metadata: complete_metadata
      })

    incomplete_log =
      insert_llm_log(%{
        api_surface: "google_generate_content",
        operation: "stream_generate",
        metadata: incomplete_metadata
      })

    unavailable_log =
      insert_llm_log(%{
        api_surface: "google_generate_content",
        operation: "count_tokens",
        metadata: %{"observation" => %{"unavailable" => true}}
      })

    unknown_log =
      insert_llm_log(%{
        api_surface: "google_generate_content",
        operation: "generate",
        metadata: %{}
      })

    antigravity_log =
      insert_llm_log(%{
        api_surface: "google_antigravity",
        operation: "stream_generate_content",
        metadata: complete_metadata
      })

    complete_log = Repo.reload!(complete_log)
    incomplete_log = Repo.reload!(incomplete_log)

    assert get_in(complete_log.metadata, ["protocol_observation", "usage_status"]) ==
             "complete"

    assert get_in(incomplete_log.metadata, ["protocol_observation", "observation_status"]) ==
             "incomplete"

    {:ok, _view, html} = live_with_sandbox(conn, "/system/logs/llm")

    assert html =~ "Protocol"
    assert html =~ "Operation"
    assert html =~ "Usage observation"
    assert html =~ "Google GenerateContent"
    assert html =~ "Google Antigravity"
    assert html =~ "Stream Generate Content"
    assert html =~ "stream_generate"
    assert html =~ "Complete"
    assert html =~ "Incomplete"
    assert html =~ "Unavailable"
    assert html =~ "Unknown"

    for {log, expected, protocol} <- [
          {complete_log, "Complete", "Google GenerateContent"},
          {incomplete_log, "Incomplete", "Google GenerateContent"},
          {unavailable_log, "Unavailable", "Google GenerateContent"},
          {unknown_log, "Unknown", "Google GenerateContent"},
          {antigravity_log, "Complete", "Google Antigravity"}
        ] do
      {:ok, _view, detail} = live_with_sandbox(conn, "/system/logs/llm/#{log.id}")

      assert detail =~ "Protocol"
      assert detail =~ "Operation"
      assert detail =~ "Usage observation"
      assert detail =~ protocol
      assert detail =~ expected
    end

    {:ok, _view, detail} = live_with_sandbox(conn, "/system/logs/llm/#{antigravity_log.id}")
    assert detail =~ "Google Antigravity"
    assert detail =~ "Stream Generate Content"
  end

  test "llm logs fall back to client ID when the client no longer exists", %{conn: conn} do
    missing_client_id = Ecto.UUID.generate()
    insert_llm_log(%{client_id: missing_client_id})
    insert_llm_log(%{client_id: nil})

    {:ok, _view, html} = live_with_sandbox(conn, "/system/logs/llm")

    assert html =~ missing_client_id
    assert html =~ ">-<"
  end

  test "llm list keeps the grid when no records match", %{conn: conn} do
    {:ok, view, html} = live_with_sandbox(conn, "/system/logs/llm?model=missing-model-xyz")
    assert has_element?(view, "#llm-logs-table-grid[phx-hook='AdminDataGrid']")
    assert has_element?(view, "#llm-logs-table thead th", "Model")
    refute has_element?(view, "#llm-logs-table tbody tr")
    refute html =~ "Try widening the time range or clearing filters."
  end

  test "llm keyset pagination via LogQuery", %{conn: _conn} do
    base = DateTime.utc_now()

    for index <- 1..55 do
      insert_llm_log(%{
        requested_model: "paginate-model",
        inserted_at: DateTime.add(base, -index, :second)
      })
    end

    filters = %{
      model: "paginate-model",
      since: DateTime.add(base, -86_400, :second),
      until: DateTime.add(base, 86_400, :second)
    }

    first_page = Backplane.LLM.LogQuery.list(filters, %{limit: 50})
    assert length(first_page) == 50

    last = List.last(first_page)

    second_page =
      Backplane.LLM.LogQuery.list(filters, %{
        limit: 50,
        cursor: {last.inserted_at, last.id}
      })

    assert length(second_page) == 5
  end

  test "mcp detail shows root timeline and child tool calls", %{conn: conn} do
    root =
      insert_mcp_log(%{
        rpc_method: "tools/call",
        request_id: "linked-req",
        trace_id: "linked-trace",
        error_message: "upstream token=super-secret"
      })

    child =
      insert_mcp_tool_call(%{
        mcp_request_id: root.event_id,
        trace_id: "linked-trace",
        tool_name: "skill::list",
        upstream_name: "skills",
        inserted_at: root.inserted_at
      })

    assert length(Backplane.MCP.LogQuery.list_tool_calls_for_request(root.event_id)) >= 1

    {:ok, view, detail} = live_with_sandbox(conn, "/system/logs/mcp/#{root.id}")
    assert detail =~ "MCP Request Detail"
    assert detail =~ "Tool call timeline"
    assert detail =~ "skill::list"
    assert detail =~ "linked-req"
    assert has_element?(view, ~s(#mcp-tool-calls-table-grid[phx-hook="AdminDataGrid"]))
    assert has_element?(view, "#mcp-tool-calls-table local-time#mcp-tool-time-#{child.id}")

    assert length(
             Floki.attribute(Floki.parse_fragment!(detail), "local-time", "id")
             |> Enum.uniq()
           ) == 2

    refute detail =~ "super-secret"
    refute detail =~ "arguments"
  end

  test "mcp detail pages the full set of unique related tool calls", %{conn: conn} do
    root = insert_mcp_log(%{trace_id: "tool-timeline-trace"})
    first = DateTime.add(root.inserted_at, -60, :second)

    for index <- 1..10 do
      insert_mcp_tool_call(%{
        mcp_request_id: root.event_id,
        trace_id: root.trace_id,
        tool_name: "timeline::call-#{index}",
        inserted_at: DateTime.add(first, index, :second)
      })
    end

    earlier =
      insert_mcp_tool_call(%{
        mcp_request_id: "other-root",
        trace_id: root.trace_id,
        tool_name: "timeline::trace-only",
        inserted_at: first
      })

    insert_mcp_tool_call(%{
      mcp_request_id: "unrelated-root",
      trace_id: "unrelated-trace",
      tool_name: "timeline::unrelated"
    })

    path = "/system/logs/mcp/#{root.id}"
    {:ok, view, _html} = live_with_sandbox(conn, path <> "?page_size=10")
    refute has_element?(view, "#mcp-tool-time-#{earlier.id}")

    render_click(view, "tool-calls-page", %{"current" => "2"})
    assert_patch(view, path <> "?page=2&page_size=10")
    assert has_element?(view, "#mcp-tool-calls-table td", "timeline::trace-only")
    refute has_element?(view, "#mcp-tool-calls-table td", "timeline::call-")
    assert has_element?(view, "#mcp-tool-calls-pagination .pagination-next[disabled]")

    render_hook(view, "filter_tool_calls", %{"tool_name" => "timeline::call-7"})
    assert has_element?(view, "#mcp-tool-calls-table td", "timeline::call-7")
    refute has_element?(view, "#mcp-tool-calls-table td", "timeline::trace-only")
  end

  test "mcp list displays client, services, method, and distinct tools", %{conn: conn} do
    client_id = Ecto.UUID.generate()
    missing_client_id = Ecto.UUID.generate()

    root =
      insert_mcp_log(%{
        client_name: "MCP Inspector",
        client_version: "2.4.0",
        client_id: client_id,
        request_id: "mcp-list-linked-request"
      })

    insert_mcp_tool_call(%{
      mcp_request_id: root.event_id,
      upstream_name: "alpha",
      tool_name: "alpha::read"
    })

    insert_mcp_tool_call(%{
      mcp_request_id: root.event_id,
      upstream_name: "zeta",
      tool_name: "zeta::list"
    })

    insert_mcp_tool_call(%{
      mcp_request_id: root.event_id,
      upstream_name: "alpha",
      tool_name: "alpha::read"
    })

    insert_mcp_tool_call(%{
      mcp_request_id: root.event_id,
      upstream_name: nil,
      tool_namespace: "managed",
      tool_name: "managed::now"
    })

    insert_mcp_log(%{client_id: missing_client_id, request_id: "mcp-list-no-provider"})
    insert_mcp_log(%{client_id: nil, request_id: "mcp-list-no-client"})

    {:ok, view, html} = live_with_sandbox(conn, "/system/logs/mcp")

    assert html =~
             ~r/<th[^>]*>\s*Client\s*<\/th>.*<th[^>]*>\s*Provider\s*<\/th>.*<th[^>]*>\s*Method\s*<\/th>.*<th[^>]*>\s*Tool\s*<\/th>/s

    assert has_element?(view, "#mcp-logs-table td[data-label=Client] button", "MCP Inspector")
    refute has_element?(view, "#mcp-logs-table td[data-label=Client] button", "2.4.0")
    assert has_element?(view, "#mcp-logs-table td[data-label='Client version']", "2.4.0")
    assert html =~ "alpha, managed, zeta"
    assert html =~ "alpha::read, managed::now, zeta::list"
    assert html =~ missing_client_id
    assert html =~ ~r/>-<\/td>/
    assert html =~ "/system/logs/mcp/#{root.id}"

    render_hook(view, "grid_filter_logs", %{
      "tool_name" => "managed::now",
      "upstream_name" => "managed"
    })

    assert has_element?(view, "#mcp-logs-table a[href='/system/logs/mcp/#{root.id}']")
    refute has_element?(view, "#mcp-logs-table tbody", missing_client_id)

    render_hook(view, "grid_filter_logs", %{
      "tool_name" => "managed::now",
      "upstream_name" => "alpha"
    })

    refute has_element?(view, "#mcp-logs-table a[href='/system/logs/mcp/#{root.id}']")
    assert has_element?(view, "#mcp-logs-table-grid[phx-hook='AdminDataGrid']")
  end

  test "mcp list shows the source IP in the client cell or its popover", %{conn: conn} do
    named =
      insert_mcp_log(%{
        client_name: "MCP Inspector",
        client_version: "2.4.0",
        remote_ip: "2001:db8::20"
      })

    client_id = Ecto.UUID.generate()
    unidentified = insert_mcp_log(%{client_id: client_id})
    insert_mcp_log(%{remote_ip: "192.0.2.20"})
    insert_mcp_log(%{})

    {:ok, view, _html} = live_with_sandbox(conn, "/system/logs/mcp")
    cell = "#mcp-logs-table td[data-label='Client']"
    popover = "mcp-log-client-#{named.id}"

    assert has_element?(view, "#{cell} > span", "192.0.2.20")
    assert has_element?(view, "#{cell} > span", "-")

    assert has_element?(
             view,
             "#{cell} button[command='toggle-popover'][commandfor='#{popover}']",
             "MCP Inspector"
           )

    assert has_element?(view, "##{popover}[popover] dd", "MCP Inspector")
    assert has_element?(view, "#mcp-logs-table td[data-label='Client version']", "2.4.0")
    assert has_element?(view, "##{popover} dd", "2001:db8::20")
    assert has_element?(view, "#mcp-log-client-#{unidentified.id} dd", client_id)
    assert has_element?(view, "#mcp-log-client-#{unidentified.id} dd", "Unavailable")
  end

  test "mcp list loads service and tool labels for subsequent pages", %{conn: conn} do
    base = DateTime.utc_now()

    for index <- 1..50 do
      insert_mcp_log(%{
        request_id: "mcp-list-page-#{index}",
        inserted_at: DateTime.add(base, -index, :second)
      })
    end

    second_page_root =
      insert_mcp_log(%{
        request_id: "mcp-list-second-page",
        inserted_at: DateTime.add(base, -51, :second)
      })

    insert_mcp_tool_call(%{
      mcp_request_id: second_page_root.event_id,
      upstream_name: "second-page-provider",
      tool_name: "second-page::tool"
    })

    {:ok, view, _html} = live_with_sandbox(conn, "/system/logs/mcp")
    html = render_click(view, "log-page", %{"current" => "2"})

    assert html =~ "second-page-provider"
    assert html =~ "second-page::tool"
    assert html =~ "/system/logs/mcp/#{second_page_root.id}"
  end

  test "audit page lists only admin operations, not tool and skill audit records", %{conn: conn} do
    Audit.log_tool_call_sync(%{
      tool_name: "day::now",
      status: "ok",
      arguments_hash: Audit.hash_arguments(%{"tz" => "UTC"})
    })

    Audit.log_skill_load_sync(%{
      skill_name: "test-skill",
      client_name: "test-client"
    })

    {:ok, event} = Backplane.Admin.Audit.record("client.create", "client", Ecto.UUID.generate())
    {:ok, _view, html} = live_with_sandbox(conn, "/system/logs/audit")
    assert html =~ "Audit Logs"
    assert html =~ "client.create"
    assert html =~ event.target_id
    assert html =~ "trusted_operator"
    refute html =~ "day::now"
    refute html =~ "test-skill"
    refute html =~ "Tool Calls"
    refute html =~ "Skill Loads"
  end

  test "jobs page preserves failed job detail with sanitized error", %{conn: conn} do
    job =
      FallbackSweepWorker.new(%{})
      |> Repo.insert!()

    Repo.update_all(from(j in Styx.Job, where: j.id == ^job.id),
      set: [
        state: "discarded",
        attempted_at: DateTime.utc_now(),
        errors: [
          %{
            "attempt" => 1,
            "at" => DateTime.to_iso8601(DateTime.utc_now()),
            "error" => "upload failed token=super-secret"
          }
        ]
      ]
    )

    {:ok, view, html} = live_with_sandbox(conn, "/system/logs/jobs?job_id=#{job.id}")

    assert has_element?(view, "#job-detail-#{job.id}", "FallbackSweepWorker")
    assert html =~ "upload failed"
    assert html =~ "[REDACTED]"
    refute html =~ "super-secret"
  end

  test "jobs pagination counts eligible states and keeps page when opening details", %{conn: conn} do
    now = DateTime.utc_now()

    jobs =
      for index <- 1..22 do
        %{
          worker: "PagingFixtures.Worker#{index}",
          args: %{},
          state: if(index == 22, do: "available", else: "completed"),
          attempted_at: DateTime.add(now, index, :second)
        }
      end

    {22, [%{id: oldest_id} | _]} = Repo.insert_all(Styx.Job, jobs, returning: [:id])

    initial_path = "/system/logs/jobs?page_size=10"
    {:ok, view, _html} = live_with_sandbox(conn, initial_path)
    assert_patch(view, initial_path)
    render_click(view, "jobs-page", %{"current" => "3"})
    assert_patch(view, "/system/logs/jobs?page=3&page_size=10")
    assert has_element?(view, "#jobs-pagination .pagination-next[disabled]")
    assert has_element?(view, "#jobs-table td[data-label='Attempt']")
    assert has_element?(view, "#jobs-table td[data-label='Max attempts']")
    refute has_element?(view, "#jobs-table td[data-label='Attempt']", "/")
    assert has_element?(view, "#jobs-table tbody tr", "PagingFixtures.Worker1")
    refute has_element?(view, "#jobs-table tbody tr", "PagingFixtures.Worker22")

    view |> element("#jobs-table a", "PagingFixtures.Worker1") |> render_click()

    assert URI.decode_query(URI.parse(assert_patch(view)).query) == %{
             "job_id" => to_string(oldest_id),
             "page" => "3",
             "page_size" => "10"
           }

    assert has_element?(view, "#job-detail-#{oldest_id}")
    assert has_element?(view, "#jobs-pagination [aria-current='page']", "3")
  end

  test "sinks page renders writer health sections", %{conn: conn} do
    {:ok, _view, html} = live_with_sandbox(conn, "/system/logs/sinks")
    assert html =~ "Observability Sinks"
    assert html =~ "LLM LogWriter"
    assert html =~ "MCP LogWriter"
    assert html =~ "Inserted records"
    assert html =~ "Request records"
    assert html =~ "Tool calls"
    refute html =~ "MCP ToolLogWriter"
    assert html =~ "Feature flags"
  end

  test "logs routes respond for all sections", %{conn: conn} do
    for path <- [
          "/system/logs",
          "/system/logs/llm",
          "/system/logs/mcp",
          "/system/logs/audit",
          "/system/logs/jobs",
          "/system/logs/sinks"
        ] do
      assert {:ok, _view, _html} = live_with_sandbox(conn, path)
    end
  end

  defp google_usage_metadata(body, transport_reason) do
    accumulator = UsageAccumulator.new(:google_generate_content_body)

    try do
      :ok = UsageAccumulator.scan_chunk(accumulator, body)
      UsageAccumulator.snapshot(accumulator, 200, transport_reason).metadata
    after
      UsageAccumulator.stop(accumulator)
    end
  end
end
