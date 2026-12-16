defmodule Backplane.Admin.DiagnosticsTest do
  use Backplane.Admin.LiveCase, async: false

  import Phoenix.LiveViewTest

  alias Backplane.Diagnostics.{
    Events,
    Issues,
    Projector,
    ReportScheduler,
    Reports,
    Resolutions,
    Sources
  }

  alias Backplane.DiagnosticsClient.{Envelope, Receipt}
  alias Backplane.Repo

  test "navigates an issue and its run with bounded reports and management feedback", %{
    conn: conn
  } do
    {issue, source} = sample_issue()
    {:ok, index, html} = live(conn, "/system/diagnostics")
    assert html =~ "Diagnostic Issues"
    assert has_element?(index, "#open-diagnostic-issue-#{issue.id}[aria-label]")

    {:ok, detail, html} = live(conn, "/system/diagnostics/issues/#{issue.id}")
    assert html =~ "Affected runs"
    assert html =~ "Fix verification"
    assert has_element?(detail, "#request-analysis")

    assert detail |> form("#diagnostics-issue-state", %{"status" => "triaged"}) |> render_submit() =~
             "Issue state updated"

    assert Issues.get(issue.id).status == "triaged"

    {:ok, _view, html} = live(conn, "/system/diagnostics/runs/#{source}/run-fixture")
    assert html =~ "Run Details"
    assert html =~ "run-fixture"
  end

  test "health, analysis settings, verification, and missing issue routes render", %{conn: conn} do
    for {path, content} <- [
          {"health", "Pending Backplane projections"},
          {"settings", "Daily calls"},
          {"resolutions", "No fix scopes have been recorded"},
          {"issues/999999999", "Diagnostic issue could not be located"}
        ] do
      assert {:ok, _view, html} = live(conn, "/system/diagnostics/" <> path)
      assert html =~ content
    end
  end

  test "analysis settings use grouped rows and keep explicit save and validation", %{conn: conn} do
    key = "diagnostics.analysis.daily_calls"
    previous = :ets.lookup(:backplane_settings, key)

    on_exit(fn ->
      :ets.delete(:backplane_settings, key)
      :ets.insert(:backplane_settings, previous)
    end)

    {:ok, view, _} = live(conn, "/system/diagnostics/settings")
    selector = ~s(form[id="diagnostics-setting-#{key}"])
    assert has_element?(view, "#diagnostics-settings.settings-list .settings-section")
    assert has_element?(view, selector <> "[phx-submit=save-setting]")
    refute has_element?(view, selector <> "[phx-change]")

    assert has_element?(
             view,
             ~s(input[id="diagnostics-value-diagnostics.host_write.enabled"][role=switch])
           )

    view |> form(selector, %{"value" => "42"}) |> render_submit()
    assert Backplane.Settings.get(key) == 42

    view |> form(selector, %{"value" => "-1"}) |> render_submit()
    assert Backplane.Settings.get(key) == 42
    assert render(view) =~ "Enter a valid value for the selected setting"
  end

  test "issue pagination uses filtered totals and preserves severity when resizing", %{conn: conn} do
    now = DateTime.utc_now()

    rows =
      for index <- 1..102 do
        %{
          fingerprint: index |> Integer.to_string(16) |> String.pad_leading(64, "0"),
          fingerprint_version: 1,
          category: "exception",
          severity: if(index == 102, do: "low", else: "high"),
          status: "open",
          first_seen_at: now,
          last_seen_at: DateTime.add(now, index, :second)
        }
      end

    {102, [%{id: oldest_id} | _]} = Repo.insert_all(Issues.Issue, rows, returning: [:id])

    {:ok, view, _html} = live(conn, "/system/diagnostics?severity=high&page_size=10")
    render_click(view, "issues-page", %{"current" => "11"})

    assert URI.decode_query(URI.parse(assert_patch(view)).query) == %{
             "severity" => "high",
             "page" => "11",
             "page_size" => "10"
           }

    assert has_element?(view, "#open-diagnostic-issue-#{oldest_id}")
    assert has_element?(view, "#diagnostics-pagination .pagination-next[disabled]")

    render_click(view, "issues-page", %{"page_size" => "20"})
    assert_patch(view, "/system/diagnostics?severity=high")
    refute has_element?(view, "#open-diagnostic-issue-#{oldest_id}")
    assert has_element?(view, "#diagnostics-pagination [aria-current='page']", "1")

    view |> form("#diagnostics-pagination-size", page_size: "1000") |> render_change()

    assert Plug.Conn.Query.decode(URI.parse(assert_patch(view)).query) == %{
             "severity" => "high",
             "page_size" => "1000"
           }

    assert has_element?(view, "#diagnostics-pagination-range", "1–101/101")
    assert has_element?(view, "#open-diagnostic-issue-#{oldest_id}")

    render_hook(view, "filter", %{"severity" => ["low", "high"], "status" => ["open"]})
    filters = Plug.Conn.Query.decode(URI.parse(assert_patch(view)).query)
    assert filters["severity"] == ["low", "high"]
    assert has_element?(view, "#diagnostics-pagination-range", "1–102/102")

    render_hook(view, "filter", %{"severity" => ["low", "high"], "status" => ["resolved"]})
    refute has_element?(view, "#open-diagnostic-issue-#{oldest_id}")
  end

  test "splits an occurrence, then merges the resulting issue through operator controls", %{
    conn: conn
  } do
    {issue, _source} = sample_issue(2)
    [occurrence | _] = Issues.occurrences(issue.id)
    {:ok, view, _html} = live(conn, "/system/diagnostics/issues/#{issue.id}")

    view
    |> form("#diagnostics-split", %{"occurrences" => to_string(occurrence.id)})
    |> render_submit()

    [split] = Enum.reject(Issues.list(), &(&1.id == issue.id))
    assert_patch(view, "/system/diagnostics/issues/#{split.id}")
    assert %{events: 1, occurrences: 1, runs: 1} = Issues.counts(split.id)

    view |> form("#diagnostics-merge", %{"destination" => to_string(issue.id)}) |> render_submit()
    assert_patch(view, "/system/diagnostics/issues/#{issue.id}")
    assert %{events: 2, occurrences: 2, runs: 1} = Issues.counts(issue.id)

    assert {:ok, _, html} = live(conn, "/system/diagnostics/issues/#{split.id}")
    assert html =~ "Merged into"
  end

  test "records and corrects a fix with retained history and current report feedback", %{
    conn: conn
  } do
    {issue, source} = sample_issue()
    {:ok, view, _} = live(conn, "/system/diagnostics/issues/#{issue.id}")

    attrs = %{
      "repository" => "fixture/app",
      "fix_sha" => String.duplicate("a", 40),
      "change_identity" => "",
      "config_digest" => "",
      "releases" => "wrong-release",
      "source_ids" => source,
      "workload" => "fixture",
      "min_runs" => "2",
      "min_seconds" => "0"
    }

    assert view |> form("#diagnostic-propose-fix", %{"resolution" => attrs}) |> render_submit() =~
             "Fix scope recorded"

    previous = Resolutions.for_issue(issue.id)
    assert has_element?(view, "#diagnostics-fix-scope summary", "Replace or correct fix scope")

    assert view
           |> form("#diagnostic-propose-fix", %{
             "resolution" => %{attrs | "fix_sha" => "incorrect"}
           })
           |> render_submit() =~ "Fix sha has invalid format"

    assert Resolutions.for_issue(issue.id).id == previous.id
    assert has_element?(view, "#diagnostics-fix-scope[open]")

    corrected = %{attrs | "fix_sha" => String.duplicate("b", 40), "releases" => "correct-release"}

    assert view
           |> form("#diagnostic-propose-fix", %{"resolution" => corrected})
           |> render_submit() =~ "Fix scope replaced"

    current = Resolutions.for_issue(issue.id)
    assert current.supersedes_id == previous.id
    assert has_element?(view, "#diagnostics-fix-history")
    assert has_element?(view, "#diagnostics-fix-#{previous.id}", "Superseded")
    assert has_element?(view, "#diagnostics-fix-#{current.id}", "Active")
    assert Resolutions.get(previous.id).releases == ["wrong-release"]
    assert Reports.get(issue.id).body["resolution"]["id"] == current.id
    assert Reports.get(issue.id).body["status"] == Issues.get(issue.id).status
  end

  defp sample_issue(copies \\ 1) do
    %{rows: [[id]]} =
      Repo.query!(
        "INSERT INTO skill_hosts (name, inserted_at, updated_at) VALUES ('diagnostics-ui-host', NOW(), NOW()) RETURNING id"
      )

    host_id = Ecto.UUID.load!(id)
    source = "diagnostics-ui-source"
    assert {:ok, _} = Sources.register(host_id, %{id: source, application: "fixture"})

    attrs = %{
      "schema_version" => 1,
      "event_type" => "exception",
      "event_id" => "view-event",
      "source_id" => source,
      "producer_epoch" => "boot",
      "source_sequence" => 1,
      "application" => "fixture",
      "occurred_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "evidence" => %{"exception" => %{"type" => "FixtureError", "code" => "fixture_error"}},
      "subject" => %{"run_id" => "run-fixture"},
      "quality" => %{"redaction_policy_version" => 1}
    }

    for sequence <- 1..copies do
      id = "view-event-#{sequence}"

      event =
        attrs
        |> Map.merge(%{"event_id" => id, "source_sequence" => sequence})
        |> put_in(["subject", "attempt_id"], "attempt-#{sequence}")

      {:ok, _, digest} = Envelope.seal(event)

      assert %{"receipts" => [%{"status" => "stored"}]} =
               Events.ingest(host_id, "fixture", [Receipt.entry(event, digest)])

      persisted = Repo.get_by!(Events.Event, source_id: source, event_id: id)
      assert {:ok, :processed} = Projector.project(persisted.id)
      assert {:ok, :refreshed} = ReportScheduler.drain_once()
    end

    [issue] = Issues.list()
    {issue, source}
  end
end
