defmodule Backplane.Admin.MemorySessionsLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Memory.Distillation
  alias Backplane.Memory.Projections.ProjectedSession

  defp seed_failed(error) do
    now = DateTime.utc_now()
    subject_id = "subj-#{System.unique_integer([:positive])}"

    Backplane.Repo.insert!(%ProjectedSession{
      subject_id: subject_id,
      host_id: "host-1",
      session_id: "sess-#{subject_id}",
      agent_id: "agent-1",
      status: "completed",
      processing_version: "1",
      input_revision: "r1",
      started_at: now,
      ended_at: DateTime.add(now, 60),
      last_event_at: now,
      inserted_at: now,
      updated_at: now
    })

    Backplane.Repo.insert!(%Distillation{
      subject_id: subject_id,
      host_id: "host-1",
      session_id: "sess-#{subject_id}",
      status: "failed",
      mode: "distill",
      last_error: error,
      due_at: now,
      inserted_at: now,
      updated_at: now
    })

    subject_id
  end

  test "failed distillation shows its error and Retry sets it pending", %{conn: conn} do
    error = String.duplicate("model rejected tools ", 12) <> "last detail"
    subject_id = seed_failed(error)
    other_id = seed_failed("other session error")
    {:ok, view, _} = live_with_sandbox(conn, "/memory/sessions")

    assert has_element?(view, "#distill-status-#{subject_id}", "failed")
    refute has_element?(view, "#distill-status-#{subject_id}", "distill")

    assert has_element?(
             view,
             "td[data-label='Distillation mode'] #distill-mode-#{subject_id}",
             "distill"
           )

    refute has_element?(view, "td[data-label='Error']", "model rejected tools")
    refute has_element?(view, "dialog#distill-error-dialog")

    assert has_element?(
             view,
             "button#distill-error-#{subject_id}[aria-label] svg[data-icon='ui:error-circle'][aria-hidden=true]"
           )

    view |> element("#distill-error-#{subject_id}") |> render_click()
    assert has_element?(view, "dialog#distill-error-dialog", "last detail")
    refute has_element?(view, "dialog#distill-error-dialog", "other session error")
    render_click(view, "cancel")
    refute has_element?(view, "dialog#distill-error-dialog")
    view |> element("#distill-error-#{other_id}") |> render_click()
    assert has_element?(view, "dialog#distill-error-dialog", "other session error")
    render_click(view, "cancel")

    view |> element("#distill-retry-#{subject_id}") |> render_click()

    assert Backplane.Repo.get!(Distillation, subject_id).status == "pending"
    assert has_element?(view, "#distill-status-#{subject_id}", "pending")
    refute has_element?(view, "#distill-retry-#{subject_id}")
    refute has_element?(view, "#distill-error-#{subject_id}")
  end

  test "a closed historical session can be explicitly distilled without an existing job", %{
    conn: conn
  } do
    subject = seed_failed("unused")
    Backplane.Repo.get!(Distillation, subject) |> Backplane.Repo.delete!()
    active_subject = seed_failed("unused")
    Backplane.Repo.get!(Distillation, active_subject) |> Backplane.Repo.delete!()

    Backplane.Repo.get!(ProjectedSession, active_subject)
    |> Ecto.Changeset.change(status: "active")
    |> Backplane.Repo.update!()

    {:ok, view, _} = live_with_sandbox(conn, "/memory/sessions")
    assert nil == Backplane.Repo.get(Distillation, subject)
    assert has_element?(view, "#distill-retry-#{subject}[aria-label*='Distill session']")
    refute has_element?(view, "#distill-retry-#{active_subject}")

    view |> element("#distill-retry-#{subject}") |> render_click()

    assert %{status: "pending", attempts: 0, records_written: 0, due_at: due} =
             Backplane.Repo.get!(Distillation, subject)

    assert DateTime.compare(due, DateTime.utc_now()) != :gt
    refute has_element?(view, "#distill-retry-#{subject}")
    assert has_element?(view, "#distill-status-#{subject}", "pending")
    assert nil == Backplane.Repo.get(Distillation, active_subject)
  end

  test "session timestamps have distinct stable IDs when every timestamp is equal", %{conn: conn} do
    subjects = [seed_failed("first"), seed_failed("second")]
    same_time = ~U[2026-12-29 02:00:00.000000Z]

    for subject <- subjects do
      Backplane.Repo.get!(ProjectedSession, subject)
      |> Ecto.Changeset.change(started_at: same_time, ended_at: same_time)
      |> Backplane.Repo.update!()
    end

    {:ok, view, _} = live_with_sandbox(conn, "/memory/sessions")

    for subject <- subjects, kind <- ~w(started ended) do
      assert has_element?(
               view,
               "local-time#memory-session-#{kind}-#{subject}[datetime='2026-12-29T02:00:00.000000Z']"
             )
    end

    ids =
      view
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.find("local-time")
      |> Floki.attribute("id")

    assert length(ids) == 4
    assert length(Enum.uniq(ids)) == 4
    render_click(view, "refresh_grid")

    assert ids ==
             view
             |> render()
             |> Floki.parse_fragment!()
             |> Floki.find("local-time")
             |> Floki.attribute("id")
  end

  test "an older session with no job remains reachable after 100 more captures", %{conn: conn} do
    now = DateTime.utc_now()

    rows =
      for i <- 1..106 do
        %{
          subject_id: "subject-#{i}",
          session_id: "session-#{i}",
          host_id: "host-#{i}",
          status: if(i == 1, do: "completed", else: "active"),
          integration: "hermes",
          processing_version: "session-v1",
          input_revision: "1",
          last_event_at: DateTime.add(now, i),
          inserted_at: now,
          updated_at: now
        }
      end

    Backplane.Repo.insert_all(ProjectedSession, rows)
    {:ok, view, _} = live_with_sandbox(conn, "/memory/sessions")

    assert_server_page_grid!(
      view,
      "#memory-sessions-table-grid",
      "q",
      ~w(session_id host_id agent_id integration status distillation)
    )

    assert has_element?(view, "#memory-sessions-pagination-range", "1–20/106")
    refute has_element?(view, "#distill-retry-subject-1")
    render_hook(view, "page", %{"current" => "6"})
    assert has_element?(view, "#distill-retry-subject-1")
    render_hook(view, "search", %{"distillation" => ["missing"], "status" => ["completed"]})
    assert has_element?(view, "#memory-sessions-pagination-range", "1–1/1")
    refute Backplane.Repo.get(Distillation, "subject-1")
    view |> element("#distill-retry-subject-1") |> render_click()
    assert has_element?(view, "#memory-sessions-pagination-range", "0–0/0")
    render_hook(view, "search", %{"distillation" => ["pending"], "q" => "HERMES"})
    assert has_element?(view, "#distill-status-subject-1", "pending")
    assert has_element?(view, "#memory-sessions-pagination-range", "1–1/1")
  end
end
