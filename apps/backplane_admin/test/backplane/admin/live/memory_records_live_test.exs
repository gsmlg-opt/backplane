defmodule Backplane.Admin.MemoryRecordsLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Memory.Records
  alias Backplane.Settings

  defp remember(attrs) do
    {:ok, r} = Records.remember(Map.merge(%{"content" => "c", "writer" => "agent"}, attrs))
    r
  end

  test "lists a remembered record with its host", %{conn: conn} do
    r = remember(%{"title" => "Deploy notes", "host_id" => "web-01"})
    {:ok, view, html} = live_with_sandbox(conn, "/memory/records")
    assert html =~ "Deploy notes"
    assert html =~ "web-01"
    assert has_element?(view, "#record-#{r.id}")
  end

  test "switches records directly in one non-modal right-hand drawer", %{conn: conn} do
    previous = remember(%{"title" => "Earlier notes"})

    {:ok, current} =
      Records.replace(previous.id, %{
        "title" => "Updated notes",
        "content" => "Full text outside the grid excerpt",
        "writer" => "user",
        "session_id" => "session-01"
      })

    other = remember(%{"content" => "Another record"})
    {:ok, view, _} = live_with_sandbox(conn, "/memory/records")
    refute has_element?(view, "#memory-record-detail")

    view |> element("#record-#{current.id}[aria-haspopup=dialog]") |> render_click()

    drawer = "#memory-record-detail.drawer-right[popover=manual][role=dialog][data-open=true]"
    assert has_element?(view, drawer)
    refute has_element?(view, "#memory-record-detail[aria-modal=true]")
    assert has_element?(view, "#record-#{current.id}[aria-expanded=true]")
    assert has_element?(view, "#memory-record-detail h2", "Updated notes")

    assert has_element?(
             view,
             "#memory-record-detail .drawer-body",
             "Full text outside the grid excerpt"
           )

    assert has_element?(view, "#memory-record-detail dd", "session-01")
    assert has_element?(view, "#memory-record-history", "Earlier notes")
    assert has_element?(view, "#memory-record-forget-reason-#{current.id}")

    view |> form("#memory-record-forget", %{"reason" => "   "}) |> render_submit()
    view |> element("#record-#{other.id}") |> render_click()
    assert has_element?(view, drawer)
    assert has_element?(view, "#record-#{current.id}[aria-expanded=false]")
    assert has_element?(view, "#record-#{other.id}[aria-expanded=true]")
    assert has_element?(view, "#memory-record-detail", "Another record")
    refute has_element?(view, "#memory-record-detail", "Updated notes")
    refute has_element?(view, "#memory-record-forget", "A reason is required")
    assert has_element?(view, "#memory-record-forget-reason-#{other.id}")
    refute has_element?(view, "#memory-record-forget-reason-#{current.id}")
    assert has_element?(view, "#memory-record-forget input[name=record_id][value='#{other.id}']")
    view |> element("#memory-record-close") |> render_click()
    refute has_element?(view, "#memory-record-detail")
    assert has_element?(view, "#record-#{other.id}[aria-expanded=false]")
  end

  test "a missing record cannot leave the previous record's actions visible", %{conn: conn} do
    r = remember(%{"title" => "First record"})
    {:ok, view, _} = live_with_sandbox(conn, "/memory/records")
    view |> element("#record-#{r.id}") |> render_click()
    assert has_element?(view, "#memory-record-forget")

    assert render_click(view, "select", %{"id" => Ecto.UUID.generate()}) =~ "Record not found"
    refute has_element?(view, "#memory-record-detail")
  end

  test "search filters records", %{conn: conn} do
    remember(%{"title" => "Alpha thing", "content" => "alpha unique"})
    remember(%{"title" => "Beta thing", "content" => "beta unique"})
    {:ok, view, _} = live_with_sandbox(conn, "/memory/records")

    html = render_hook(view, "search", %{"q" => "alpha"})
    assert html =~ "Alpha thing"
    refute html =~ "Beta thing"
  end

  test "pages all text matches and sorts before fetching a page", %{conn: conn} do
    records =
      for index <- 1..127 do
        remember(%{
          "title" => "Grid record #{index}",
          "content" => if(index <= 52, do: "matched", else: "unrelated"),
          "observed_at" =>
            DateTime.to_iso8601(DateTime.add(~U[2020-01-01 00:00:00Z], index, :second))
        })
      end

    {:ok, view, _} = live_with_sandbox(conn, "/memory/records")
    assert has_element?(view, "#memory-records-pagination-range", "1–20/127")
    sorting = [%{"columnId" => "observed_at", "direction" => "asc"}]
    render_hook(view, "search", %{"q" => "matched", "sorting" => sorting})
    assert has_element?(view, "#memory-records-pagination-range", "1–20/52")
    assert has_element?(view, "#record-#{hd(records).id}")

    render_click(view, "page", %{"current" => "2"})
    assert has_element?(view, "#memory-records-pagination-range", "21–40/52")
    refute has_element?(view, "#record-#{hd(records).id}")

    view |> element("#record-#{Enum.at(records, 20).id}") |> render_click()
    assert has_element?(view, "#memory-record-detail", "Grid record 21")
    view |> element("#memory-record-close") |> render_click()
    assert has_element?(view, "#memory-records-pagination-range", "21–40/52")
    assert has_element?(view, "#record-#{Enum.at(records, 20).id}")
    refute has_element?(view, "#record-#{hd(records).id}")

    render_click(view, "page", %{"current" => "3"})
    assert has_element?(view, "#memory-records-pagination-range", "41–52/52")
    assert has_element?(view, "#record-#{Enum.at(records, 51).id}")
    refute has_element?(view, "#record-#{Enum.at(records, 52).id}")

    render_hook(view, "search", %{"q" => "unrelated"})
    assert has_element?(view, "#memory-records-pagination-range", "1–20/75")
  end

  test "combines selected kinds with status and writer before paging", %{conn: conn} do
    a = remember(%{"kind" => "note", "writer" => "agent"})
    b = remember(%{"kind" => "procedure", "writer" => "agent"})
    other = remember(%{"kind" => "procedure", "writer" => "user"})
    assert {:ok, _} = Records.forget(b.id, "done")
    {:ok, view, _} = live_with_sandbox(conn, "/memory/records")

    render_hook(view, "search", %{
      "kind" => ["note", "procedure"],
      "writer" => ["agent"],
      "status" => ["active", "forgotten"]
    })

    assert has_element?(view, "#record-#{a.id}")
    assert has_element?(view, "#record-#{b.id}")
    refute has_element?(view, "#record-#{other.id}")

    render_hook(view, "search", %{})
    assert has_element?(view, "#record-#{other.id}")
    refute has_element?(view, "#record-#{b.id}")
  end

  test "forget with a reason removes the record from the default list", %{conn: conn} do
    r = remember(%{"title" => "Stale fact"})
    {:ok, view, _} = live_with_sandbox(conn, "/memory/records")

    view |> element("#record-#{r.id}") |> render_click()
    assert has_element?(view, "#memory-record-detail")
    assert has_element?(view, "#memory-record-forget input[name=reason][required][pattern]")

    view |> form("#memory-record-forget", %{"reason" => "   "}) |> render_submit()
    assert has_element?(view, "#record-#{r.id}")

    assert has_element?(
             view,
             "#memory-record-detail input[name=reason][aria-invalid=true]"
           )

    assert has_element?(view, "#memory-record-forget", "A reason is required")

    view |> element("#memory-record-close") |> render_click()
    view |> element("#record-#{r.id}") |> render_click()
    refute has_element?(view, "#memory-record-forget", "A reason is required")

    html = view |> form("#memory-record-forget", %{"reason" => "outdated"}) |> render_submit()
    refute html =~ "Stale fact"
    refute has_element?(view, "#memory-record-detail")

    assert {:ok, %{record: %{status: "forgotten", forgotten_reason: "outdated"}}} =
             Records.get(r.id)

    html =
      render_hook(view, "search", %{"include_inactive" => "true"})

    assert html =~ "Stale fact"
    view |> element("#record-#{r.id}") |> render_click()
    assert has_element?(view, "#memory-record-detail", "outdated")
    refute has_element?(view, "#memory-record-forget")
  end

  test "forget with an unknown id flashes not found", %{conn: conn} do
    {:ok, view, _} = live_with_sandbox(conn, "/memory/records")

    html =
      render_submit(view, "forget", %{
        "record_id" => Ecto.UUID.generate(),
        "reason" => "gone"
      })

    assert html =~ "Record not found"
    assert Process.alive?(view.pid)
  end

  test "an invalid filter flashes an error instead of crashing", %{conn: conn} do
    {:ok, view, _} = live_with_sandbox(conn, "/memory/records")

    html = render_hook(view, "search", %{"since" => "not-a-date"})

    assert html =~ "Invalid filter"
    assert Process.alive?(view.pid)
  end

  describe "overview" do
    test "warns when memory.llm_model is unset and hides the warning when set", %{conn: conn} do
      assert :ok = Settings.set("memory.llm_model", "")

      {:ok, view, html} = live_with_sandbox(conn, "/memory")
      assert html =~ "Distillation is off: memory.llm_model is not configured."
      assert has_element?(view, "#memory-llm-model-warning")

      assert :ok = Settings.set("memory.llm_model", "prov/model")
      {:ok, view, html} = live_with_sandbox(Phoenix.ConnTest.build_conn(), "/memory")
      refute html =~ "Distillation is off"
      refute has_element?(view, "#memory-llm-model-warning")
    end

    test "shows record counts", %{conn: conn} do
      remember(%{
        "kind" => "fact",
        "property" => "p",
        "subjects" => [%{"type" => "a", "key" => "b"}]
      })

      {:ok, _view, html} = live_with_sandbox(conn, "/memory")
      assert html =~ "fact"
    end
  end
end
