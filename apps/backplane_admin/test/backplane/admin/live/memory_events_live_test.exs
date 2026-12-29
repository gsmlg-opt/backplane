defmodule Backplane.Admin.MemoryEventsLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Memory.Events

  test "paging and metadata filters reach older events without exposing envelopes", %{conn: conn} do
    time = DateTime.utc_now()

    for i <- 1..105 do
      assert {:ok, _} =
               Events.append(%{
                 stream_id: "paging",
                 host_id: "host-#{i}",
                 agent_id: "agent",
                 session_id: "session-#{i}",
                 event_type:
                   if(i == 1, do: "agent.session.started", else: "agent.prompt.submitted"),
                 content: "sensitive message",
                 occurred_at: DateTime.add(time, i)
               })
    end

    {:ok, view, html} = live_with_sandbox(conn, "/memory/events")
    refute html =~ "sensitive message"
    assert has_element?(view, "#memory-events-pagination-range", "1–20/105")

    assert_server_page_grid!(
      view,
      "#memory-events-table-grid",
      "q",
      ~w(event_type host_id agent_id integration session_id)
    )

    render_hook(view, "page", %{"current" => 6})
    assert has_element?(view, "#memory-events-pagination-range", "101–105/105")
    assert has_element?(view, "td", "session-1")
    render_hook(view, "search", %{"event_type" => ["agent.session.started"], "q" => "host-1"})
    assert has_element?(view, "#memory-events-pagination-range", "1–1/1")
    render_hook(view, "search", %{"q" => "%_"})
    assert has_element?(view, "#memory-events-pagination-range", "0–0/0")
    assert has_element?(view, "#memory-events-table-grid")
    render_hook(view, "search", %{"agent_id" => "AGENT"})
    assert has_element?(view, "#memory-events-pagination-range", "1–20/105")
  end
end
