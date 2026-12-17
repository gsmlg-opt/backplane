defmodule Backplane.Memory.LifecycleCaptureTest do
  use Backplane.Memory.DataCase, async: false

  import Backplane.Memory.IngestFixtures

  alias Backplane.Memory.{Distillation, Ingest}
  alias Backplane.Memory.Projections.{ProjectedSession, Rebuild, Source}

  test "Sigma turn and child boundaries survive ingestion without closing the journal" do
    session = "journal:child"
    child = %{"parent_session_id" => "journal:root", "child_session_id" => "runtime:child"}

    events =
      lifecycle("sigma", session, [
        {"session-start", "agent.session.started", %{}},
        {"subagent-start", "agent.subagent.started", child},
        {"pre-compact", "agent.context.pre_compact", %{"trigger" => "auto"}},
        {"post-compact", "agent.context.post_compact", %{"trigger" => "auto"}},
        {"stop", "agent.turn.stopped", %{"turn_id" => "turn:1"}},
        {"stop", "agent.turn.stopped", %{"turn_id" => "turn:2"}},
        {"subagent-stop", "agent.subagent.stopped", child}
      ])

    ingest!(events, "accepted")
    ingest!(events, "duplicate")
    assert {:ok, stored} = Source.events("host-1", session)
    assert Enum.map(stored, & &1.id) == Enum.map(events, & &1["event_id"])
    assert Enum.all?(stored, &(&1.integration == "sigma" and &1.source_client_id == "sigma"))

    for index <- [1, 6] do
      event = Enum.at(stored, index)
      assert event.parent_session_id == "journal:root"
      assert event.payload["source"]["payload"] == child
    end

    assert {:ok, %{session_status: "active", subject_id: subject}} =
             Rebuild.session("host-1", session)

    assert is_nil(repo().get!(ProjectedSession, subject).ended_at)
    refute repo().get(Distillation, subject)
  end

  defp lifecycle(integration, session, hooks) do
    for {{hook, type, payload}, sequence} <- Enum.with_index(hooks, 1) do
      id = Ecto.UUID.generate()

      source = %{
        "schema_version" => "1.0",
        "session_id" => session,
        "event_id" => id,
        "timestamp" => "2026-12-17T00:00:00Z",
        "cwd" => "/workspace/backplane",
        "payload" => payload
      }

      valid_event(%{
        "integration" => integration,
        "client_id" => integration,
        "agent_id" => integration,
        "session_id" => session,
        "parent_session_id" => payload["parent_session_id"],
        "event_id" => id,
        "event_type" => type,
        "occurred_at" => source["timestamp"],
        "sequence" => sequence,
        "idempotency_key" => "#{integration}:#{hook}:#{id}",
        "payload" => %{"hook" => hook, "source" => source}
      })
    end
  end

  defp ingest!(events, expected) do
    batch = %{"batch_id" => Ecto.UUID.generate(), "host_id" => "host-1", "events" => events}

    assert {:ok, %{"results" => results}} =
             Ingest.ingest_batch(ingest_auth_context("host-1"), batch)

    assert Enum.map(results, & &1["status"]) == List.duplicate(expected, length(events))
  end
end
