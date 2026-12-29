defmodule Backplane.Memory.DistillTest do
  use Backplane.Memory.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Backplane.Memory.{Distillation, Distillations}
  alias Backplane.Memory.Distill
  alias Backplane.Memory.Projections.ProjectedObservation

  defmodule FakeProvider do
    @behaviour Backplane.AgentRuntime.ConversationAdapter

    @impl true
    def stream(request, _context) do
      send(
        Application.fetch_env!(:backplane_memory, :distill_test_pid),
        {:provider_request, request}
      )

      [%{type: :response_started}, %{type: :response_failed, error: "boom from provider"}]
    end
  end

  # Replies with text only and never calls a tool.
  defmodule TextOnlyProvider do
    @behaviour Backplane.AgentRuntime.ConversationAdapter

    @impl true
    def stream(_request, _context) do
      [
        %{type: :response_started},
        %{type: :response_completed, message: %{role: :assistant, content: "Done."}}
      ]
    end
  end

  # Stateless scripted model: reads the chunk, reports it to the test, then fails the
  # chunk if an observation starts with "boom", writes a worklog for an observation
  # containing "write", or finishes.
  defmodule ChunkProvider do
    @behaviour Backplane.AgentRuntime.ConversationAdapter

    @impl true
    def stream(request, _context) do
      pid = Application.fetch_env!(:backplane_memory, :distill_test_pid)

      case Enum.filter(request.messages, &(&1[:role] == :tool)) do
        [] ->
          call("c0", "read_chunk", %{})

        [read] ->
          %{"observations" => observations} = body = Formata.JSON.decode!(read.result.content)
          send(pid, {:chunk_read, body})
          act(observations)

        _ ->
          text()
      end
    end

    defp act(observations) do
      cond do
        Enum.any?(observations, &String.starts_with?(&1["content"], "boom")) ->
          [%{type: :response_started}, %{type: :response_failed, error: "boom from provider"}]

        obs = Enum.find(observations, &String.contains?(&1["content"], "write")) ->
          call("c1", "write_memory", %{
            "kind" => "worklog",
            "content" => "worked on " <> obs["event_id"],
            "source_event_ids" => [obs["event_id"]]
          })

        true ->
          text()
      end
    end

    defp call(id, name, arguments) do
      call = %{id: id, name: name, arguments: arguments}

      [
        %{type: :response_started},
        %{type: :tool_call_completed, tool_call: call},
        %{
          type: :response_completed,
          message: %{role: :assistant, content: [Map.put(call, :type, :tool_call)]}
        }
      ]
    end

    defp text do
      [
        %{type: :response_started},
        %{type: :response_completed, message: %{role: :assistant, content: "Done."}}
      ]
    end
  end

  defmodule CallbackProvider do
    @behaviour Backplane.AgentRuntime.ConversationAdapter

    @impl true
    def stream(request, %{on_request: callback}) do
      callback.()
      ChunkProvider.stream(request, %{})
    end
  end

  setup do
    previous = Application.get_env(:backplane_memory, :distill_provider)
    on_exit(fn -> restore(:distill_provider, previous) end)
    Application.put_env(:backplane_memory, :distill_test_pid, self())
    on_exit(fn -> Application.delete_env(:backplane_memory, :distill_test_pid) end)
    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:backplane_memory, key)
  defp restore(key, value), do: Application.put_env(:backplane_memory, key, value)

  defp insert_row(subject_id) do
    now = DateTime.utc_now()

    repo().insert!(%Distillation{
      subject_id: subject_id,
      host_id: "host-d",
      session_id: "sess-#{subject_id}",
      agent_id: "claude",
      integration: "claude_code",
      status: "running",
      mode: "distill",
      due_at: now,
      inserted_at: now,
      updated_at: now
    })
  end

  defp insert_observation(subject_id, seq, content \\ nil) do
    now = DateTime.utc_now()

    repo().insert!(%ProjectedObservation{
      event_id: Ecto.UUID.generate(),
      subject_id: subject_id,
      host_id: "host-d",
      session_id: "sess-#{subject_id}",
      source_sequence: seq,
      event_type: "tool_use",
      occurred_at: now,
      content: content || "content #{seq}",
      processing_version: "v1",
      input_revision: "r1",
      inserted_at: now,
      updated_at: now
    })
  end

  defp row(id), do: repo().get!(Distillation, id)

  test "an empty session completes with zero records and no provider call" do
    Application.put_env(:backplane_memory, :distill_provider, FakeProvider)
    insert_row("empty")

    assert :ok = Distill.run("empty")

    assert %{status: "completed", records_written: 0} = row("empty")
    refute_received {:provider_request, _}
  end

  defp reads do
    receive do
      {:chunk_read, body} -> [body | reads()]
    after
      0 -> []
    end
  end

  defp read_event_ids,
    do: reads() |> Enum.flat_map(& &1["observations"]) |> Enum.map(& &1["event_id"])

  test "a successful run completes the row" do
    Application.put_env(:backplane_memory, :distill_provider, ChunkProvider)
    insert_row("ok")
    insert_observation("ok", 1)

    assert :ok = Distill.run("ok")
    assert %{status: "completed", records_written: 0, last_error: nil} = row("ok")
  end

  test "a failing provider fails the row with chunk and reason" do
    Application.put_env(:backplane_memory, :distill_provider, FakeProvider)
    insert_row("bad")
    insert_observation("bad", 1)

    ExUnit.CaptureLog.capture_log(fn -> assert :ok = Distill.run("bad") end)

    assert %{status: "failed", last_error: "chunk 1/1: " <> rest} = row("bad")
    assert rest =~ "boom from provider"
    assert Distillations.counts()["failed"] == 1
  end

  test "an unknown subject is a no-op" do
    assert :ok = Distill.run("missing")
  end

  describe "lifecycle upgrade" do
    import Backplane.Memory.IngestFixtures

    alias Backplane.Memory.Ingest
    alias Backplane.Memory.Projections.{ProjectedSession, Rebuild, Source}

    test "retry refreshes a completed v1 session before read_chunk without recapture" do
      session = Ecto.UUID.generate()

      events =
        lifecycle_events("sigma", session, [
          {"user-prompt-submit", "agent.prompt.submitted",
           %{"content" => "check tags", "message_id" => "m1"}},
          {"session-end", "agent.session.ended", %{"reason" => "normal"}}
        ])

      batch = %{"batch_id" => Ecto.UUID.generate(), "host_id" => "host-1", "events" => events}

      assert {:ok, %{"results" => [%{"status" => "accepted"}, %{"status" => "accepted"}]}} =
               Ingest.ingest_batch(ingest_auth_context("host-1"), batch)

      assert {:ok, %{subject_id: subject}} = Rebuild.session("host-1", session)
      assert {:ok, original} = Source.events("host-1", session)

      # Model the rows left by v1, including a completed run with a zero watermark.
      repo().update_all(from(s in ProjectedSession, where: s.subject_id == ^subject),
        set: [processing_version: "session-v1"]
      )

      repo().update_all(
        from(o in ProjectedObservation,
          where: o.subject_id == ^subject,
          update: [
            set: [
              content: o.event_type,
              message: o.event_type,
              processing_version: "observations-v1"
            ]
          ]
        ),
        []
      )

      :ok = Distillations.complete(subject)
      assert {:ok, %{distilled_through_sequence: 0}} = Distillations.retry(subject)
      assert [%{subject_id: ^subject}] = Distillations.claim_due(DateTime.utc_now(), 1)
      assert :ok = Distill.run(subject, provider: ChunkProvider)
      assert [%{"observations" => [%{"event_id" => id, "content" => "check tags"}]}] = reads()
      assert id == hd(events)["event_id"]
      assert %{status: "completed", distilled_through_sequence: 1} = row(subject)
      assert repo().get!(ProjectedSession, subject).processing_version == "session-v2"
      assert {:ok, ^original} = Source.events("host-1", session)
      assert :ok = Distill.run(subject, provider: ChunkProvider)
      assert reads() == []
    end

    test "retry restores skipped v1 lifecycle payloads below an already processed observation" do
      for integration <- ["sigma", "synapsis"] do
        session = Ecto.UUID.generate()

        events =
          lifecycle_events(integration, session, [
            {"user-prompt-submit", "agent.prompt.submitted", %{"content" => "restored prompt"}},
            {"post-tool-use", "agent.tool.completed",
             %{"tool_name" => "Bash", "result" => "already processed"}},
            {"session-end", "agent.session.ended", %{"reason" => "normal"}}
          ])

        assert {:ok, _} =
                 Ingest.ingest_batch(ingest_auth_context("host-1"), %{
                   "batch_id" => Ecto.UUID.generate(),
                   "host_id" => "host-1",
                   "events" => events
                 })

        assert {:ok, %{subject_id: subject}} = Rebuild.session("host-1", session)
        [prompt, processed, _ended] = events

        repo().update_all(from(s in ProjectedSession, where: s.subject_id == ^subject),
          set: [processing_version: "session-v1"]
        )

        repo().update_all(
          from(o in ProjectedObservation, where: o.event_id == ^prompt["event_id"]),
          set: [
            content: "agent.prompt.submitted",
            message: "agent.prompt.submitted",
            processing_version: "observations-v1"
          ]
        )

        repo().update_all(from(d in Distillation, where: d.subject_id == ^subject),
          set: [distilled_through_sequence: 2, records_written: 1, status: "completed"]
        )

        # The migration preserves useful processed observations and excludes the
        # bare lifecycle row which Chunker never sent to the old model.
        repo().insert_all(Backplane.Memory.Distill.Receipt, [
          %{
            subject_id: subject,
            event_id: processed["event_id"],
            inserted_at: DateTime.utc_now()
          }
        ])

        assert {:ok, _} = Distillations.start_session(subject)
        assert :ok = Distill.run(subject, provider: ChunkProvider)
        assert read_event_ids() == [prompt["event_id"]]

        assert %{status: "completed", records_written: 1, distilled_through_sequence: 2} =
                 row(subject)

        assert repo().get!(ProjectedSession, subject).processing_version == "session-v2"
      end
    end
  end

  describe "tool input (finding 1)" do
    import Backplane.Memory.IngestFixtures

    alias Backplane.Memory.Ingest
    alias Backplane.Memory.Projections.{Rebuild, Source}

    test "a PostToolUse event's tool_input.command reaches read_chunk" do
      Application.put_env(:backplane_memory, :distill_provider, ChunkProvider)
      host = "host-ti"
      session = "sess-ti-#{System.unique_integer([:positive])}"

      payload = %{
        "hook" => "post-tool-use",
        "source" => %{
          "session_id" => session,
          "tool_name" => "Bash",
          "tool_input" => %{"command" => "cd /srv/backplane && mix ecto.migrate"},
          "tool_response" => %{"stdout" => "migrated"}
        }
      }

      event =
        valid_event(%{
          "host_id" => host,
          "session_id" => session,
          "sequence" => 1,
          "event_type" => "agent.tool.completed",
          "idempotency_key" => "#{host}:#{session}:1",
          "payload" => payload
        })

      assert {:ok, %{"results" => [%{"status" => "accepted"}]}} =
               Ingest.ingest_batch(ingest_auth_context(host), %{
                 "batch_id" => Ecto.UUID.generate(),
                 "host_id" => host,
                 "events" => [event]
               })

      ended =
        valid_event(%{
          "host_id" => host,
          "session_id" => session,
          "sequence" => 2,
          "event_type" => "agent.session.ended",
          "idempotency_key" => "#{host}:#{session}:2",
          "payload" => %{"hook" => "session-end", "source" => %{}}
        })

      assert {:ok, _} =
               Ingest.ingest_batch(ingest_auth_context(host), %{
                 "batch_id" => Ecto.UUID.generate(),
                 "host_id" => host,
                 "events" => [ended]
               })

      assert {:ok, %{session_status: "completed"}} = Rebuild.session(host, session)
      subject_id = Source.subject_id!(host, session)

      assert :ok = Distill.run(subject_id)
      assert %{status: "completed"} = row(subject_id)

      assert [%{"observations" => [observation]}] = reads()
      assert observation["input"] =~ "cd /srv/backplane && mix ecto.migrate"
    end
  end

  describe "progress, heartbeat and chunk cap (findings 2 and 3)" do
    test "reopening during a model request defers its writes and observation receipts" do
      subject = "reopened-request"
      initial = insert_row(subject)
      observation = insert_observation(subject, 1, "write after close")
      now = DateTime.utc_now()

      projection =
        repo().insert!(%Backplane.Memory.Projections.ProjectedSession{
          subject_id: subject,
          host_id: initial.host_id,
          session_id: initial.session_id,
          status: "completed",
          processing_version: "session-v2",
          input_revision: "revision",
          last_event_at: now,
          inserted_at: now,
          updated_at: now
        })

      {:ok, once} = Agent.start_link(fn -> false end)

      callback = fn ->
        unless Agent.get_and_update(once, &{&1, true}) do
          repo().update!(Ecto.Changeset.change(projection, status: "active"))
        end
      end

      opts = [provider: CallbackProvider, provider_context: %{on_request: callback}]

      ExUnit.CaptureLog.capture_log(fn -> assert :ok = Distill.run(subject, opts) end)

      assert %{status: "pending", attempts: 0, records_written: 0, distilled_through_sequence: 0} =
               row(subject)

      assert repo().aggregate(Backplane.Memory.Record, :count) == 0
      assert repo().aggregate(Backplane.Memory.Distill.Receipt, :count) == 0
      assert :ok = Distill.run(subject, opts)
      assert %{status: "pending", attempts: 0} = row(subject)
      _ = reads()

      projection
      |> repo().reload!()
      |> Ecto.Changeset.change(status: "completed")
      |> repo().update!()

      assert :ok = Distill.run(subject, opts)
      assert read_event_ids() == [observation.event_id]

      assert %{status: "completed", records_written: 1, distilled_through_sequence: 1} =
               row(subject)
    end

    test "a close scheduled during model processing keeps a later pass for late events" do
      subject = "during-run"
      insert_row(subject)
      first = insert_observation(subject, 3, "write first")
      {:ok, once} = Agent.start_link(fn -> false end)

      callback = fn ->
        unless Agent.get_and_update(once, &{&1, true}) do
          late = insert_observation(subject, 2, "write late")

          send(
            Application.fetch_env!(:backplane_memory, :distill_test_pid),
            {:late_event, late.event_id}
          )

          assert {:ok, %{status: "running"}} =
                   Distillations.schedule(Map.from_struct(row(subject)))
        end
      end

      opts = [provider: CallbackProvider, provider_context: %{on_request: callback}]
      assert :ok = Distill.run(subject, opts)
      assert read_event_ids() == [first.event_id]
      assert %{status: "pending", records_written: 1} = row(subject)
      assert_received {:late_event, late_id}
      assert :ok = Distill.run(subject, opts)
      assert read_event_ids() == [late_id]

      assert %{status: "completed", records_written: 2, distilled_through_sequence: 3} =
               row(subject)
    end

    test "an expired attempt cannot write Memory after another worker claims the session" do
      subject = "expired-run"
      insert_row(subject)
      insert_observation(subject, 1, "write stale")
      {:ok, once} = Agent.start_link(fn -> false end)

      callback = fn ->
        unless Agent.get_and_update(once, &{&1, true}) do
          repo().update_all(from(d in Distillation, where: d.subject_id == ^subject),
            set: [status: "pending"]
          )

          assert [%{subject_id: ^subject, attempts: 1}] =
                   Distillations.claim_due(DateTime.utc_now(), 1)
        end
      end

      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok =
                 Distill.run(subject,
                   provider: CallbackProvider,
                   provider_context: %{on_request: callback}
                 )
      end)

      assert %{status: "running", attempts: 1, records_written: 0} = row(subject)
      assert repo().aggregate(Backplane.Memory.Record, :count) == 0
      assert repo().aggregate(Backplane.Memory.Distill.Receipt, :count) == 0
    end

    test "late observations below the watermark are processed once on retry" do
      Application.put_env(:backplane_memory, :distill_provider, ChunkProvider)
      insert_row("late")
      first = insert_observation("late", 3, "write first")
      assert :ok = Distill.run("late")
      assert read_event_ids() == [first.event_id]

      late = insert_observation("late", 2, "write late")
      assert {:ok, _} = Distillations.retry("late")
      assert :ok = Distill.run("late")
      assert read_event_ids() == [late.event_id]

      assert %{status: "completed", records_written: 2, distilled_through_sequence: 3} =
               row("late")

      assert {:ok, _} = Distillations.retry("late")
      assert :ok = Distill.run("late")
      assert read_event_ids() == []
      assert %{records_written: 2} = row("late")
    end

    test "processes at most 20 chunks per run, then requeues and continues from the watermark" do
      Application.put_env(:backplane_memory, :distill_provider, ChunkProvider)
      insert_row("big")
      # ~4 KB each: five observations per 24 KB chunk, so 105 observations make 21 chunks.
      for seq <- 1..105, do: insert_observation("big", seq, String.duplicate("x", 4_000))

      assert :ok = Distill.run("big")

      first = row("big")
      assert first.status == "pending"
      assert first.distilled_through_sequence == 100
      assert first.heartbeat_at
      assert length(reads()) == 20

      assert :ok = Distill.run("big")
      assert %{status: "completed", distilled_through_sequence: 105} = row("big")
      assert length(reads()) == 1
    end

    test "a reopened session only distills observations after the watermark" do
      Application.put_env(:backplane_memory, :distill_provider, ChunkProvider)
      insert_row("reopen")
      a = insert_observation("reopen", 1, "write first")
      assert :ok = Distill.run("reopen")

      assert %{status: "completed", records_written: 1, distilled_through_sequence: 1} =
               row("reopen")

      assert read_event_ids() == [a.event_id]

      b = insert_observation("reopen", 2, "write second")

      repo().update_all(from(d in Distillation, where: d.subject_id == "reopen"),
        set: [status: "running"]
      )

      assert :ok = Distill.run("reopen")
      assert read_event_ids() == [b.event_id]

      assert %{status: "completed", records_written: 2, distilled_through_sequence: 2} =
               row("reopen")
    end

    test "a failure keeps completed chunks' progress and the retry resumes after them" do
      Application.put_env(:backplane_memory, :distill_provider, ChunkProvider)
      insert_row("partial")
      big = String.duplicate("x", 4_000)
      for seq <- 1..4, do: insert_observation("partial", seq, big)
      insert_observation("partial", 5, "write " <> big)
      insert_observation("partial", 6, "boom " <> big)

      ExUnit.CaptureLog.capture_log(fn -> assert :ok = Distill.run("partial") end)

      failed = row("partial")
      assert %{status: "failed", records_written: 1, distilled_through_sequence: 5} = failed
      assert failed.last_error =~ "chunk 2/2"
      _ = reads()

      {:ok, _} = Distillations.retry("partial")
      ExUnit.CaptureLog.capture_log(fn -> assert :ok = Distill.run("partial") end)

      assert [%{"observations" => [%{"content" => "boom " <> _}]}] = reads()
      assert %{records_written: 1} = row("partial")
    end
  end

  describe "tool calling (finding 4)" do
    test "a model that never calls a tool fails the run naming the model" do
      Application.put_env(:backplane_memory, :distill_provider, TextOnlyProvider)
      insert_row("notools")
      insert_observation("notools", 1)

      ExUnit.CaptureLog.capture_log(fn -> assert :ok = Distill.run("notools") end)

      assert %{status: "failed", last_error: error} = row("notools")
      assert error =~ "made no tool calls"
      assert error =~ "memory.llm_model must support tool calling"
    end
  end

  def capture_usage(_, _, metadata, pid), do: send(pid, {:usage, metadata})

  defmodule MemoryProvider do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, owner) do
      {:ok, body, conn} = read_body(conn)
      params = Formata.JSON.decode!(body)

      send(
        owner,
        {:provider, params["model"], get_req_header(conn, "authorization"),
         get_req_header(conn, "x-backplane-memory-capture")}
      )

      case {conn.request_path, params} do
        {"/v1/responses", %{"input" => input, "stream" => true}} ->
          results =
            for %{"type" => "function_call_output", "output" => result} <- input, do: result

          {events, output} =
            case results do
              [] ->
                tool("read_chunk", %{})

              [read] ->
                [obs] = Formata.JSON.decode!(read)["observations"]

                tool("write_memory", %{
                  kind: "worklog",
                  content: "verified memory",
                  source_event_ids: [obs["event_id"]]
                })

              _ ->
                {[%{type: "response.output_text.delta", delta: "Done"}], []}
            end

          last = %{
            type: "response.completed",
            response: %{
              id: "resp_#{length(results)}",
              status: "completed",
              output: output,
              usage: %{input_tokens: 7, output_tokens: 2, total_tokens: 9}
            }
          }

          stream(conn, events ++ [last])

        {"/v1/messages", %{"messages" => messages, "stream" => true, "system" => [_]}} ->
          send(owner, {:messages, get_req_header(conn, "anthropic-version")})

          results =
            for %{"content" => [%{"type" => "tool_result", "tool_use_id" => id}]} <- messages,
                do: id

          events =
            case results do
              [] ->
                [
                  %{
                    type: "content_block_start",
                    index: 0,
                    content_block: %{type: "tool_use", id: "read", name: "read_chunk", input: %{}}
                  },
                  %{type: "content_block_stop", index: 0},
                  %{type: "message_delta", delta: %{stop_reason: "tool_use"}}
                ]

              ["read"] ->
                [
                  %{
                    type: "content_block_start",
                    index: 0,
                    content_block: %{type: "text", text: ""}
                  },
                  %{
                    type: "content_block_delta",
                    index: 0,
                    delta: %{type: "text_delta", text: "Done"}
                  },
                  %{type: "content_block_stop", index: 0},
                  %{type: "message_delta", delta: %{stop_reason: "end_turn"}}
                ]
            end

          stream(
            conn,
            [
              %{
                type: "message_start",
                message: %{model: params["model"], usage: %{input_tokens: 9}}
              }
            ] ++ events ++ [%{type: "message_stop"}]
          )

        {"/v1/embeddings", %{"input" => inputs}} ->
          data =
            Enum.with_index(inputs, fn _, index ->
              %{index: index, embedding: List.duplicate(0.25, 2560)}
            end)

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Formata.JSON.encode!(%{data: data}))
      end
    end

    defp stream(conn, events) do
      conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)

      Enum.reduce(events, conn, fn event, conn ->
        {:ok, conn} = chunk(conn, "data: " <> Formata.JSON.encode!(event) <> "\n\n")
        conn
      end)
    end

    defp tool(name, args) do
      item = %{
        type: "function_call",
        id: "fc_" <> name,
        call_id: name,
        name: name,
        arguments: Formata.JSON.encode!(args)
      }

      {[
         %{type: "response.output_item.added", output_index: 0, item: %{item | arguments: ""}},
         %{type: "response.output_item.done", output_index: 0, item: item}
       ], [item]}
    end
  end

  describe "internal LLM routing under required public authentication" do
    setup do
      mode = Application.fetch_env!(:backplane_auth, :resource_auth_mode)
      Application.put_env(:backplane_auth, :resource_auth_mode, :required)
      on_exit(fn -> Application.put_env(:backplane_auth, :resource_auth_mode, mode) end)
      :ok
    end

    test "loopback requests with Memory headers still need an authorized bearer" do
      {:ok, _, token} =
        Backplane.Clients.issue_client(%{
          name: "memory-models-only",
          scopes: ["llm::models"],
          active: true
        })

      for {path, origin} <- [
            {"/v1/responses", "agent"},
            {"/v1/messages", "agent"},
            {"/v1/embeddings", "embedding"}
          ] do
        conn =
          Plug.Test.conn(:post, path, "{}")
          |> Plug.Conn.put_req_header("content-type", "application/json")
          |> Plug.Conn.put_req_header("x-backplane-memory-origin", origin)
          |> Plug.Conn.put_req_header("x-backplane-memory-capture", "skip")

        assert conn.remote_ip == {127, 0, 0, 1}
        assert Backplane.LLM.Router.call(conn, []).status == 401
        scoped = Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> token)
        assert Backplane.LLM.Router.call(scoped, []).status == 403
      end
    end

    test "retry writes a record and the embedding worker fills its vector without a gateway token" do
      configure_memory_models()
      configure_providers()
      handler = make_ref()

      :ok =
        :telemetry.attach(
          handler,
          [:backplane, :llm, :request],
          &__MODULE__.capture_usage/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      id = Ecto.UUID.generate()
      insert_row(id)
      insert_observation(id, 1)
      ExUnit.CaptureLog.capture_log(fn -> Distillations.fail(id, "HTTP 401") end)
      assert {:ok, _} = Distillations.retry(id)
      assert :ok = Distill.run(id)
      assert %{status: "completed", records_written: 1} = row(id)
      assert_received {:provider, "chat", ["Bearer provider-key"], ["skip"]}

      assert_received {:usage, %{model: "chat", input_tokens: 7, output_tokens: 2}}
      session = "sess-" <> id

      vector =
        from(r in Backplane.Memory.Record, where: r.session_id == ^session, select: r.embedding)

      assert is_nil(repo().one!(vector))
      :ets.insert(:backplane_settings, {"memory.embed_model", "memory-vector/vector"})
      assert :ok = Backplane.Memory.Workers.EmbedRecordsWorker.perform(%Styx.Job{})
      assert_received {:provider, "vector", ["Bearer provider-key"], ["skip"]}
      assert Pgvector.to_list(repo().one!(vector)) == List.duplicate(0.25, 2560)
    end

    test "a guarded write enqueues embedding only after the claim transaction commits" do
      configure_memory_models()
      configure_providers()
      :ets.insert(:backplane_settings, {"memory.embed_model", "memory-vector/vector"})
      id = Ecto.UUID.generate()
      insert_row(id)
      insert_observation(id, 1)
      assert :ok = Distill.run(id)
      assert %{status: "completed", records_written: 1} = row(id)
      assert_received {:provider, "vector", ["Bearer provider-key"], ["skip"]}
      session = "sess-" <> id

      vector =
        repo().one!(
          from r in Backplane.Memory.Record, where: r.session_id == ^session, select: r.embedding
        )

      assert length(Pgvector.to_list(vector)) == 2560
    end

    test "Responses with lifecycle tracking admits each Memory tool round" do
      configure_memory_models()
      configure_providers(true)
      id = Ecto.UUID.generate()
      insert_row(id)
      insert_observation(id, 1)
      assert :ok = Distill.run(id)
      assert %{status: "completed", records_written: 1} = row(id)
      assert repo().aggregate(Backplane.LLM.ResponseRoute, :count) == 3
    end

    test "Messages streams through the internal proxy and receives the read_chunk result" do
      configure_memory_models()
      :ets.insert(:backplane_settings, {"memory.llm_api", "messages"})
      configure_providers()
      id = Ecto.UUID.generate()
      insert_row(id)
      insert_observation(id, 1)
      assert :ok = Distill.run(id)
      assert %{status: "completed", records_written: 0} = row(id)
      assert_received {:messages, [_version]}
      assert_received {:messages, [_version]}
    end

    defp configure_memory_models do
      keys = ~w(memory.proxy_credential memory.llm_api memory.llm_model memory.embed_model)
      saved = Enum.flat_map(keys, &:ets.lookup(:backplane_settings, &1))

      on_exit(fn ->
        Enum.each(keys, &:ets.delete(:backplane_settings, &1))
        :ets.insert(:backplane_settings, saved)
        Backplane.LLM.ModelResolver.clear_cache()
      end)

      :ets.delete(:backplane_settings, "memory.proxy_credential")

      :ets.insert(:backplane_settings, [
        {"memory.llm_api", "responses"},
        {"memory.llm_model", "memory-chat/chat"},
        {"memory.embed_model", nil}
      ])
    end

    defp configure_providers(lifecycle \\ false) do
      alias Backplane.LLM.{
        ModelResolver,
        Provider,
        ProviderApi,
        ProviderModel,
        ProviderModelSurface
      }

      {:ok, server} = Gaoxy.HTTP.start_link(plug: {MemoryProvider, self()}, port: 0)
      %{local: {:ok, {_ip, port}}} = Gaoxy.info(server, :http)
      on_exit(fn -> if Process.alive?(server), do: Gaoxy.stop(server) end)
      url = "http://localhost:#{port}"

      {:ok, _} =
        Backplane.Settings.Credentials.store("memory-test-provider", "provider-key", "llm")

      {:ok, provider} =
        Provider.create(%{name: "memory-chat", credential: "memory-test-provider"})

      {:ok, model} =
        ProviderModel.create(%{provider_id: provider.id, model: "chat", source: :manual})

      for {surface, protocol} <- [{:openai, :openai_responses}, {:anthropic, :anthropic_messages}] do
        {:ok, api} =
          ProviderApi.create(%{
            provider_id: provider.id,
            api_surface: surface,
            native_protocols: [protocol],
            responses_lifecycle: lifecycle and surface == :openai,
            base_url: url
          })

        {:ok, _} =
          ProviderModelSurface.create(%{
            provider_model_id: model.id,
            provider_api_id: api.id,
            enabled: true
          })
      end

      {:ok, _} =
        Backplane.Embedding.create_provider_with_model(%{
          "name" => "memory-vector",
          "credential" => "memory-test-provider",
          "enabled" => "true",
          "base_url" => url,
          "default_headers" => "{}",
          "model" => "vector",
          "display_name" => "Vector",
          "model_enabled" => "true",
          "metadata" => "{}"
        })

      ModelResolver.clear_cache()
    end
  end
end
