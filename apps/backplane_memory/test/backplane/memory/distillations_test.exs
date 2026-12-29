defmodule Backplane.Memory.DistillationsTest do
  use Backplane.Memory.DataCase, async: false

  alias Backplane.Memory.{Distillation, Distillations, Records}
  alias Backplane.Memory.Ingest
  alias Backplane.Memory.Projections.{ProjectedSession, Rebuild, Source}

  import Backplane.Memory.IngestFixtures

  defp unique(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp ingest!(host, session, seq, type) do
    event =
      valid_event(%{
        "event_id" => Ecto.UUID.generate(),
        "host_id" => host,
        "session_id" => session,
        "sequence" => seq,
        "event_type" => type,
        "occurred_at" => "2026-08-04T01:0#{seq}:00.000Z",
        "idempotency_key" => "#{host}:#{session}:#{seq}:#{type}"
      })

    assert {:ok, %{"results" => [%{"status" => "accepted"}]}} =
             Ingest.ingest_batch(ingest_auth_context(host), %{
               "batch_id" => Ecto.UUID.generate(),
               "host_id" => host,
               "events" => [event]
             })
  end

  defp row(host, session), do: repo().get(Distillation, Source.subject_id!(host, session))

  defp insert_row(attrs) do
    now = DateTime.utc_now()

    struct!(
      Distillation,
      Map.merge(
        %{
          subject_id: unique("subj"),
          status: "pending",
          mode: "distill",
          due_at: now,
          inserted_at: now,
          updated_at: now
        },
        attrs
      )
    )
    |> repo().insert!()
  end

  defp project_row(row, status) do
    now = DateTime.utc_now()

    repo().insert!(%ProjectedSession{
      subject_id: row.subject_id,
      host_id: row.host_id || "host-d",
      session_id: row.session_id || "session-#{row.subject_id}",
      status: status,
      processing_version: "session-v2",
      input_revision: "revision",
      last_event_at: now,
      inserted_at: now,
      updated_at: now
    })
  end

  describe "session-close trigger" do
    test "ending a session creates a pending row due after the delay" do
      s = unique("close")
      ingest!("host-d", s, 1, "agent.session.started")
      Rebuild.session("host-d", s)
      assert row("host-d", s) == nil

      before = DateTime.utc_now()
      ingest!("host-d", s, 2, "agent.session.ended")
      assert {:ok, _} = Rebuild.session("host-d", s)

      r = row("host-d", s)
      assert r.status == "pending"
      assert r.mode == "distill"
      assert r.host_id == "host-d" and r.session_id == s
      assert_in_delta DateTime.diff(r.due_at, before), 600, 5
    end

    test "a sequence gap waits at least the grace period and filling it restores the normal delay" do
      key = "memory.event_gap_grace_seconds"
      previous = :ets.lookup(:backplane_settings, key)
      :ets.insert(:backplane_settings, {key, 1200})

      on_exit(fn ->
        :ets.delete(:backplane_settings, key)
        :ets.insert(:backplane_settings, previous)
      end)

      s = unique("gap")
      ingest!("host-d", s, 1, "agent.session.started")
      ingest!("host-d", s, 3, "agent.session.ended")
      assert {:ok, _} = Rebuild.session("host-d", s)
      assert_in_delta DateTime.diff(row("host-d", s).due_at, DateTime.utc_now()), 1200, 5

      ingest!("host-d", s, 2, "agent.prompt.submitted")
      assert {:ok, _} = Rebuild.session("host-d", s)
      assert_in_delta DateTime.diff(row("host-d", s).due_at, DateTime.utc_now()), 600, 5
    end

    test "stopped transition creates no row" do
      s = unique("stop")
      ingest!("host-d", s, 1, "agent.session.started")
      ingest!("host-d", s, 2, "agent.session.stopped")
      assert {:ok, %{session_status: "stopped"}} = Rebuild.session("host-d", s)
      assert row("host-d", s) == nil
    end

    test "reopening and closing again resets the row to pending" do
      s = unique("reopen")
      ingest!("host-d", s, 1, "agent.session.started")
      ingest!("host-d", s, 2, "agent.session.ended")
      Rebuild.session("host-d", s)
      id = Source.subject_id!("host-d", s)
      :ok = Distillations.complete(id)
      assert row("host-d", s).status == "completed"

      ingest!("host-d", s, 3, "agent.session.started")
      Rebuild.session("host-d", s)
      assert row("host-d", s).status == "completed"

      ingest!("host-d", s, 4, "agent.session.ended")
      Rebuild.session("host-d", s)
      assert row("host-d", s).status == "pending"
    end

    test "resume arriving in one batch (completed -> completed) reschedules" do
      s = unique("resume")
      ingest!("host-d", s, 1, "agent.session.started")
      ingest!("host-d", s, 2, "agent.session.ended")
      Rebuild.session("host-d", s)
      id = Source.subject_id!("host-d", s)
      :ok = Distillations.complete(id)

      ingest!("host-d", s, 3, "agent.session.started")
      ingest!("host-d", s, 4, "agent.session.ended")
      assert {:ok, %{session_status: "completed"}} = Rebuild.session("host-d", s)
      assert row("host-d", s).status == "pending"
    end

    test "rebuilding an unchanged closed session does not reschedule" do
      s = unique("idem")
      ingest!("host-d", s, 1, "agent.session.started")
      ingest!("host-d", s, 2, "agent.session.ended")
      Rebuild.session("host-d", s)
      :ok = Distillations.complete(Source.subject_id!("host-d", s))

      Rebuild.session("host-d", s)
      assert row("host-d", s).status == "completed"
    end

    test "mode is review when the agent self-wrote records for the session" do
      s = unique("review")

      {:ok, _} =
        Records.remember(%{
          "kind" => "note",
          "content" => "self note",
          "writer" => "agent",
          "host_id" => "host-d",
          "session_id" => s
        })

      ingest!("host-d", s, 1, "agent.session.started")
      ingest!("host-d", s, 2, "agent.session.ended")
      Rebuild.session("host-d", s)
      assert row("host-d", s).mode == "review"
    end
  end

  describe "state machine" do
    test "active and stopped sessions defer pending work and cannot be retried" do
      for status <- ["active", "stopped"] do
        pending = insert_row(%{})
        projection = project_row(pending, status)
        assert [] = Distillations.claim_due(DateTime.utc_now(), 10)
        assert nil == Distillations.start_run(pending.subject_id)
        assert %{status: "pending", attempts: 0} = repo().get!(Distillation, pending.subject_id)

        repo().update!(Ecto.Changeset.change(pending, status: "failed"))
        assert {:error, :not_found} = Distillations.retry(pending.subject_id)
        assert {:error, :not_found} = Distillations.start_session(pending.subject_id)
        assert %{status: "failed"} = repo().get!(Distillation, pending.subject_id)

        repo().update!(Ecto.Changeset.change(projection, status: "completed"))
        assert {:ok, %{status: "pending"}} = Distillations.retry(pending.subject_id)
        assert [claim] = Distillations.claim_due(DateTime.utc_now(), 1)
        assert claim.subject_id == pending.subject_id
        assert :ok = Distillations.complete(claim)
      end
    end

    test "a job claimed before reopening returns to pending without starting the model" do
      pending = insert_row(%{})
      projection = project_row(pending, "completed")
      assert [claim] = Distillations.claim_due(DateTime.utc_now(), 1)
      repo().update!(Ecto.Changeset.change(projection, status: "active"))
      assert nil == Distillations.start_run(claim.subject_id, claim.attempts)

      assert %{status: "pending", attempts: 1, distilled_through_sequence: 0} =
               repo().get!(Distillation, pending.subject_id)

      assert [] = Distillations.claim_due(DateTime.utc_now(), 1)
    end

    test "claim_due respects limit, skips future rows, increments attempts" do
      now = DateTime.utc_now()
      a = insert_row(%{due_at: DateTime.add(now, -20)})
      b = insert_row(%{due_at: DateTime.add(now, -10)})
      f = insert_row(%{due_at: DateTime.add(now, 3600)})

      assert [claimed] = Distillations.claim_due(now, 1)
      assert claimed.subject_id == a.subject_id
      assert claimed.status == "running"
      assert claimed.attempts == 1
      assert claimed.started_at
      assert claimed.heartbeat_at

      assert [second] = Distillations.claim_due(now, 5)
      assert second.subject_id == b.subject_id
      assert repo().get(Distillation, f.subject_id).status == "pending"
      assert Distillations.running_count() == 2
    end

    test "claim_due recomputes mode" do
      s = unique("mode")
      r = insert_row(%{host_id: "h", session_id: s})

      {:ok, _} =
        Records.remember(%{
          "kind" => "note",
          "content" => "x",
          "writer" => "agent",
          "host_id" => "h",
          "session_id" => s
        })

      assert [%{mode: "review"}] = Distillations.claim_due(DateTime.utc_now(), 1)
      assert repo().get(Distillation, r.subject_id).mode == "review"
    end

    test "schedule preserves a running claim and requests another pass" do
      r = insert_row(%{status: "running", mode: "distill"})

      assert {:ok, %{status: "running"}} =
               Distillations.schedule(%{
                 subject_id: r.subject_id,
                 host_id: "h",
                 session_id: "s",
                 agent_id: nil,
                 integration: nil
               })

      assert %{status: "running", rerun_requested: true} =
               repo().get!(Distillation, r.subject_id)

      assert :ok = Distillations.complete(r)

      assert %{status: "pending", rerun_requested: false} =
               repo().get!(Distillation, r.subject_id)
    end

    test "a stale attempt cannot write progress, heartbeat or finish the replacement" do
      old = DateTime.add(DateTime.utc_now(), -1800)
      first = insert_row(%{status: "running", attempts: 1, started_at: old, heartbeat_at: old})
      assert 1 = Distillations.reset_stale_running(DateTime.add(DateTime.utc_now(), -900))
      assert [second] = Distillations.claim_due(DateTime.utc_now(), 1)
      assert second.attempts == 2

      assert {:error, :claim_lost} =
               Distillations.record_chunk(first, [Ecto.UUID.generate()], 4, 1)

      assert {0, _} = Distillations.heartbeat(first)
      assert :ok = Distillations.complete(first)
      assert :ok = Distillations.requeue(first)

      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Distillations.fail(first, "old failure")
      end)

      assert %{status: "running", attempts: 2, records_written: 0} =
               repo().get!(Distillation, first.subject_id)
    end

    test "a delayed job cannot run a later attempt" do
      row = insert_row(%{status: "running", attempts: 3})
      assert nil == Distillations.start_run(row.subject_id, 2)
      assert %{attempts: 3} = Distillations.start_run(row.subject_id, 3)
      assert nil == Distillations.start_run("missing", 1)
    end

    test "block_due then unblock_all round-trips" do
      now = DateTime.utc_now()
      a = insert_row(%{due_at: DateTime.add(now, -5)})
      f = insert_row(%{due_at: DateTime.add(now, 500)})

      assert ExUnit.CaptureLog.capture_log(fn ->
               assert Distillations.block_due(now, "memory.llm_model not configured") == 1
             end) =~ "memory.llm_model not configured"

      blocked = repo().get(Distillation, a.subject_id)
      assert blocked.status == "blocked"
      assert blocked.last_error == "memory.llm_model not configured"
      assert repo().get(Distillation, f.subject_id).status == "pending"

      assert Distillations.unblock_all() == 1
      assert repo().get(Distillation, a.subject_id).status == "pending"
      assert Distillations.counts()["pending"] == 2
    end

    test "fail logs and stores the reason; complete keeps recorded progress" do
      a = insert_row(%{status: "running"})

      assert ExUnit.CaptureLog.capture_log(fn -> Distillations.fail(a.subject_id, "boom") end) =~
               "boom"

      assert %{status: "failed", last_error: "boom"} = repo().get(Distillation, a.subject_id)

      :ok = Distillations.record_progress(a.subject_id, 7, 4)
      :ok = Distillations.complete(a.subject_id)

      assert %{status: "completed", records_written: 4, distilled_through_sequence: 7} =
               repo().get(Distillation, a.subject_id)

      assert %{} = Distillations.for_subjects([a.subject_id])
    end

    test "a heartbeat during a long chunk prevents requeue without advancing the watermark" do
      old = DateTime.add(DateTime.utc_now(), -1800)
      row = insert_row(%{status: "running", started_at: old, heartbeat_at: old})
      Distillations.heartbeat(row.subject_id)
      assert Distillations.reset_stale_running(DateTime.add(DateTime.utc_now(), -900)) == 0

      assert %{status: "running", records_written: 0, distilled_through_sequence: 0} =
               repo().get!(Distillation, row.subject_id)
    end

    test "reset_stale_running and retry" do
      now = DateTime.utc_now()
      a = insert_row(%{status: "running", started_at: DateTime.add(now, -7200)})
      fresh = insert_row(%{status: "running", started_at: now})

      assert Distillations.reset_stale_running(DateTime.add(now, -3600)) == 1
      assert repo().get(Distillation, a.subject_id).status == "pending"
      assert repo().get(Distillation, fresh.subject_id).status == "running"

      # A long multi-chunk run keeps its heartbeat fresh and is not reset.
      long =
        insert_row(%{status: "running", started_at: DateTime.add(now, -7200), heartbeat_at: now})

      stale =
        insert_row(%{
          status: "running",
          started_at: DateTime.add(now, -7200),
          heartbeat_at: DateTime.add(now, -7200)
        })

      assert Distillations.reset_stale_running(DateTime.add(now, -3600)) == 1
      assert repo().get(Distillation, long.subject_id).status == "running"
      assert repo().get(Distillation, stale.subject_id).status == "pending"

      f = insert_row(%{status: "failed", last_error: "x"})
      assert {:ok, %{status: "pending", last_error: nil}} = Distillations.retry(f.subject_id)
      assert {:error, :not_found} = Distillations.retry("missing")
      assert {:error, :not_found} = Distillations.retry(fresh.subject_id)
    end
  end

  test "a late event below the maximum sequence reschedules a closed session" do
    session = unique("late")
    ingest!("host-d", session, 1, "agent.session.started")
    ingest!("host-d", session, 3, "agent.session.ended")
    assert {:ok, _} = Rebuild.session("host-d", session)
    subject = Source.subject_id!("host-d", session)
    assert :ok = Distillations.complete(subject)
    ingest!("host-d", session, 2, "conversation.user_message")
    assert {:ok, _} = Rebuild.session("host-d", session)
    assert %{status: "pending"} = repo().get!(Distillation, subject)
  end
end
