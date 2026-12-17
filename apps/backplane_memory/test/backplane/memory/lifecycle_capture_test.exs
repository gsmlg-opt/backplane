defmodule Backplane.Memory.LifecycleCaptureTest do
  use Backplane.Memory.DataCase, async: false

  import Backplane.Memory.IngestFixtures

  alias Backplane.Memory.{Distillation, Ingest}
  alias Backplane.Memory.Distill.Chunker

  alias Backplane.Memory.Projections.{
    ProjectedObservation,
    ProjectedSession,
    Rebuild,
    Snapshot,
    Source
  }

  test "Sigma turn and child boundaries survive ingestion without closing the journal" do
    session = "journal:child"
    child = %{"parent_session_id" => "journal:root", "child_session_id" => "runtime:child"}

    events =
      lifecycle_events("sigma", session, [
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

  for integration <- ~w(sigma synapsis) do
    test "#{integration} prompts and public tool outcomes reach chunks in journal order" do
      session = Ecto.UUID.generate()

      events =
        lifecycle_events(unquote(integration), session, [
          {"session-start", "agent.session.started", %{}},
          {"user-prompt-submit", "agent.prompt.submitted",
           %{"message_id" => "m1", "content" => "Check the release"}},
          tool("call:1", "read", false, "version file"),
          tool("call:2", "check", true, %{"status" => 1, "errors" => ["missing tag"]}),
          tool("call:3", "list", false, [%{"version" => "1.0"}]),
          tool("call:4", "exists", false, false),
          tool("call:5", "count", false, 0),
          tool("call:6", "lookup", true, nil),
          {"session-end", "agent.session.ended", %{"reason" => "normal"}}
        ])

      ingest!(events, "accepted")
      assert {:ok, original} = Source.events("host-1", session)

      assert {:ok, %{session_status: "completed", subject_id: subject} = result} =
               Rebuild.session("host-1", session)

      rows = observations(subject)
      assert Enum.map(rows, & &1.event_id) == Enum.map(events, & &1["event_id"])
      assert Enum.all?(rows, &(&1.message == &1.content))
      assert [chunk] = Chunker.chunks(Enum.reverse(rows))

      assert Enum.map(chunk, & &1["event_id"]) ==
               events |> Enum.slice(1, 7) |> Enum.map(& &1["event_id"])

      assert Enum.map(chunk, &{&1["tool"], &1["error"], &1["content"]}) == [
               {nil, nil, "Check the release"},
               {"read", nil, "version file"},
               {"check", true, ~s({"errors":["missing tag"],"status":1})},
               {"list", nil, ~s([{"version":"1.0"}])},
               {"exists", nil, "false"},
               {"count", nil, "0"},
               {"lookup", true, "null"}
             ]

      snapshot = repo().get_by!(Snapshot, subject_id: subject, projector: "session")

      assert %{"tools" => 6, "errors" => 2, "by_tool" => %{"check" => 1}} =
               snapshot.read_model["counts"]

      assert Enum.all?(rows, &(&1.processing_version == "observations-v2"))
      assert result.states["session"].processing_version == "session-v2"
      assert result.states["observations"].processing_version == "observations-v2"
      assert {:ok, rebuilt} = Rebuild.session("host-1", session)
      assert rebuilt.output_revisions == result.output_revisions
      assert {:ok, ^original} = Source.events("host-1", session)
      ingest!(events, "duplicate")
    end
  end

  test "oversized event-store payloads still project the filtered lifecycle content" do
    session = "journal:large"
    result = "<private>hidden</private>" <> String.duplicate("é", 132_000)
    events = lifecycle_events("sigma", session, [tool("public", "read", true, result)])
    ingest!(events, "accepted")
    assert {:ok, [event]} = Source.events("host-1", session)
    assert event.payload["_backplane"]["payload"]["truncated"]
    assert {:ok, %{subject_id: subject}} = Rebuild.session("host-1", session)
    assert [row] = observations(subject)
    assert row.content == event.raw_envelope["payload"]["source"]["payload"]["result"]
    assert [[%{"tool" => "read", "error" => true, "content" => text}]] = Chunker.chunks([row])
    assert String.starts_with?(text, "[REDACTED]")
    refute text =~ "hidden"
    assert String.valid?(text) and byte_size(text) <= 4_000
  end

  test "nested fields do not leak from other clients, unknown schemas or mismatched hooks" do
    for {integration, version, hook} <- [
          {"codex", "1.0", "post-tool-use"},
          {"sigma", "2.0", "post-tool-use"},
          {"synapsis", "1.0", "session-end"}
        ] do
      session = Ecto.UUID.generate()
      [event] = lifecycle_events(integration, session, [tool("call", "check", true, "unrelated")])

      payload =
        event["payload"] |> put_in(["source", "schema_version"], version) |> Map.put("hook", hook)

      ingest!(
        [
          %{
            event
            | "payload" => payload,
              "payload_hash" => Ingest.EventValidator.payload_hash(payload)
          }
        ],
        "accepted"
      )

      assert {:ok, %{subject_id: subject}} = Rebuild.session("host-1", session)

      assert [%{tool_name: nil, is_error: false, content: "agent.tool.completed"}] =
               observations(subject)
    end
  end

  defp observations(subject) do
    repo().all(
      from(o in ProjectedObservation,
        where: o.subject_id == ^subject,
        order_by: o.source_sequence
      )
    )
  end

  defp tool(id, name, failed, result) do
    {"post-tool-use", "agent.tool.completed",
     %{"tool_call_id" => id, "tool_name" => name, "is_error" => failed, "result" => result}}
  end

  defp ingest!(events, expected) do
    batch = %{"batch_id" => Ecto.UUID.generate(), "host_id" => "host-1", "events" => events}

    assert {:ok, %{"results" => results}} =
             Ingest.ingest_batch(ingest_auth_context("host-1"), batch)

    assert Enum.map(results, & &1["status"]) == List.duplicate(expected, length(events))
  end
end
