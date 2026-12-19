defmodule Backplane.Memory.ShellHistory.DistillationTest do
  use Backplane.Memory.DataCase, async: false

  import ExUnit.CaptureLog

  alias Backplane.Memory.{Record, Records, ShellHistory}
  alias Backplane.Memory.ShellHistory.Distillation
  alias Backplane.Memory.ShellHistory.Distillation.{Candidate, Evidence, Source, Worker}
  alias Backplane.Memory.ShellHistory.Distillation.Task, as: DistillationTask

  defmodule FakeModel do
    @behaviour Backplane.Memory.ShellHistory.Distillation.Model

    @impl true
    def propose(request) do
      Application.fetch_env!(:backplane_memory, :shell_history_distillation_test_reply).(request)
    end
  end

  @content "For this repository's release checks, compile the project first, run the isolated regression suite, and inspect the final report before approval."
  @summary "The project owner verified that compilation precedes the isolated regression suite for release validation."
  @validation "The owner reviewed the final report and confirmed the reusable release procedure."

  setup do
    keys = [
      :embed_model,
      :shell_history_distillation,
      :shell_history_distillation_model_adapter,
      :shell_history_distillation_test_reply
    ]

    previous = Map.new(keys, &{&1, Application.fetch_env(:backplane_memory, &1)})

    Application.put_env(:backplane_memory, :shell_history_distillation,
      enabled: true,
      model: "synthetic-model",
      timeout_ms: 1_000
    )

    Application.put_env(:backplane_memory, :shell_history_distillation_model_adapter, FakeModel)
    model!(&proposal/1)

    unless Process.whereis(Backplane.Memory.Distill.TaskSupervisor) do
      start_supervised!({Task.Supervisor, name: Backplane.Memory.Distill.TaskSupervisor})
    end

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:backplane_memory, key, value)
        {key, :error} -> Application.delete_env(:backplane_memory, key)
      end)
    end)

    :ok
  end

  test "R10: 1,000 ordinary commands produce no task or memory; two confirmed runs produce one memory" do
    access = grant!()
    events = for n <- 1..1_000, do: event(n, "printf synthetic-ordinary-#{n}")
    for batch <- Enum.chunk_every(events, 50), do: push!(access, batch)

    assert repo().aggregate(Record, :count, :id) == 0
    assert repo().aggregate(DistillationTask, :count, :id) == 0
    assert repo().aggregate(Evidence, :count, :id) == 0
    assert no_memory_events?()
    refute_received {:model_request, _}

    first = select!(access, hd(events))
    assert first["status"] == "awaiting_model"
    assert repo().aggregate(Candidate, :count, :id) == 0
    refute_received {:model_request, _}

    authorized = authorize!(access, first)
    assert :ok = run(authorized)
    assert_received {:model_request, request}
    refute inspect(request) =~ hd(events)["command"]
    refute inspect(request) =~ hd(events)["event_id"]
    refute inspect(request) =~ access.host_id
    refute inspect(request) =~ access.account
    assert repo().aggregate(Record, :count, :id) == 0

    [candidate] = candidates!(access, first)
    assert candidate["status"] == "pending_confirmation"

    assert {:error, :confirmation_required} =
             Distillation.confirm(access.host_id, access.account, candidate["id"], %{
               "digest" => candidate["digest"]
             })

    assert {:ok, published} = confirm(access, candidate)
    record = repo().get!(Record, published["memory_record_id"])
    assert record.writer == "memory_agent"
    assert record.kind == "procedure"
    assert record.source_event_ids == []
    assert record.content == @content
    assert record.integration == "shell_history_distillation"

    second = select!(access, Enum.at(events, 1))
    assert :ok = run(authorize!(access, second))
    [repeated] = candidates!(access, second)
    assert {:ok, duplicate} = confirm(access, repeated)
    assert duplicate["status"] == "duplicate"
    assert duplicate["memory_record_id"] == record.id
    assert repo().get!(Record, record.id).updated_at == record.updated_at
    assert repo().aggregate(Record, :count, :id) == 1
    assert no_memory_events?()
  end

  test "model authorization and worker retries are idempotent, and jobs contain IDs only" do
    {access, event} = history!()
    task = select!(access, event)
    attrs = authorization(task)
    assert {:ok, authorized} = manually_authorize(access, task, attrs)
    assert {:ok, ^authorized} = manually_authorize(access, task, attrs)

    jobs =
      repo().all(
        from(j in Styx.Job,
          where: j.worker == "Backplane.Memory.ShellHistory.Distillation.Worker"
        )
      )

    assert [job] = jobs
    assert Map.keys(job.args) |> Enum.sort() == ["authorization_version", "task_id"]
    assert :ok = run(authorized)
    assert :ok = run(authorized)
    assert_received {:model_request, _}
    refute_received {:model_request, _}

    [candidate] = candidates!(access, task)
    assert {:ok, result} = confirm(access, candidate)
    assert {:ok, ^result} = confirm(access, candidate)
    assert repo().aggregate(Record, :count, :id) == 1
  end

  test "a retried human confirmation cannot schedule embedding again after the first job leaves" do
    {access, event} = history!()
    candidate = ready!(access, event)
    Application.put_env(:backplane_memory, :embed_model, "synthetic-embedding")

    Styx.Testing.with_testing_mode(:manual, fn ->
      jobs = from(j in Styx.Job, where: j.worker == "Backplane.Memory.Workers.EmbedRecordsWorker")
      assert {:ok, result} = confirm(access, candidate)
      assert [job] = repo().all(jobs)
      repo().delete!(job)
      assert {:ok, ^result} = confirm(access, candidate)
      refute repo().exists?(jobs)
    end)
  end

  test "a duplicate worker cannot cancel the in-flight request that consumed the last call" do
    {access, e} = history!()
    task = select!(access, e)
    authorized = authorize!(access, task, 1)

    model!(fn request ->
      assert {:error, :busy} = run(authorized)
      proposal(request)
    end)

    assert :ok = run(authorized)
    assert [_candidate] = candidates!(access, task)
    assert_received {:model_request, _}
    refute_received {:model_request, _}
    assert repo().get!(DistillationTask, task["id"]).calls_used == 1
  end

  test "an expired running lease can receive a new explicit grant without accepting the old job" do
    {access, e} = history!()
    task = select!(access, e)
    old = authorize!(access, task, 1)

    repo().update_all(from(t in DistillationTask, where: t.id == ^task["id"]),
      set: [
        status: "running",
        calls_used: 1,
        run_token: Ecto.UUID.generate(),
        lease_expires_at: DateTime.add(DateTime.utc_now(), -1, :second)
      ]
    )

    renewed = authorize!(access, old, 2)
    assert renewed["model_authorization_version"] == old["model_authorization_version"] + 1
    assert :ok = run(old)
    refute_received {:model_request, _}
    assert :ok = run(renewed)
    assert [_candidate] = candidates!(access, task)
    assert_received {:model_request, _}
    refute_received {:model_request, _}
  end

  test "an older approval cannot reset the call budget after a second grant is consumed" do
    {access, e} = history!()
    task = select!(access, e)
    model!(fn _ -> {:error, :model_unavailable} end)
    first = authorization(task, 1)

    assert {:ok, initial} = manually_authorize(access, task, first)
    assert :ok = run(initial)

    next =
      first
      |> Map.put("expected_version", initial["model_authorization_version"])
      |> Map.update!("expires_at", &DateTime.add(&1, 10, :second))

    assert {:ok, renewed} = manually_authorize(access, task, next)
    assert :ok = run(renewed)

    assert {:ok, %{"calls_used" => 1, "model_authorization_version" => 2}} =
             manually_authorize(access, task, next)

    for stale <- [
          first,
          Map.delete(first, "expected_version"),
          Map.delete(next, "expected_version")
        ] do
      assert {:error, :stale_authorization_version} = manually_authorize(access, task, stale)
    end

    assert :ok = run(initial)
    assert :ok = run(renewed)
    assert_received {:model_request, _}
    assert_received {:model_request, _}
    refute_received {:model_request, _}
    assert repo().get!(DistillationTask, task["id"]).model_authorization_version == 2
    assert repo().get!(DistillationTask, task["id"]).calls_used == 1
  end

  test "seconds and milliseconds persist as UTC microseconds and equivalent requests share a digest" do
    {access, e} = history!()
    expiry = DateTime.utc_now() |> DateTime.add(1_800, :second) |> DateTime.truncate(:second)
    attrs = Map.put(selection(access, e), "expires_at", DateTime.to_iso8601(expiry))
    assert {:ok, task} = Distillation.authorize_summaries(access.host_id, access.account, attrs)

    same = Map.put(attrs, "expires_at", expiry)
    assert {:ok, ^task} = Distillation.authorize_summaries(access.host_id, access.account, same)
    assert repo().get!(DistillationTask, task["id"]).expires_at.microsecond == {0, 6}

    instant = DateTime.add(expiry, -600, :second)
    milliseconds = %{instant | microsecond: {123_000, 3}}
    microseconds = %{instant | microsecond: {123_000, 6}}

    approval =
      authorization(task)
      |> Map.delete("expected_version")
      |> Map.put("expires_at", DateTime.to_iso8601(milliseconds))

    assert {:ok, approved} = manually_authorize(access, task, approval)
    retry = Map.merge(approval, %{"expected_version" => 0, "expires_at" => microseconds})
    assert {:ok, ^approved} = manually_authorize(access, task, retry)
    assert repo().get!(DistillationTask, task["id"]).model_expires_at == microseconds
  end

  test "R8: History read permissions, another account and another origin do not grant task access" do
    read_only = grant!(permissions: [:push, :pull])
    e = event(1)
    push!(read_only, [e])

    assert {:error, :forbidden} =
             Distillation.authorize_summaries(
               read_only.host_id,
               read_only.account,
               selection(read_only, e)
             )

    {access, e} = history!()
    task = select!(access, e)
    other = grant!(group_id: access.group_id)

    assert {:error, :forbidden} =
             Distillation.review(access.host_id, "another-account", task["id"])

    assert {:error, :forbidden} = Distillation.review(other.host_id, other.account, task["id"])
    assert repo().aggregate(Record, :count, :id) == 0
    refute_received {:model_request, _}
  end

  test "R8: cross-group, forged and stale source revisions cannot authorize summaries" do
    {access, e} = history!()
    {other, foreign} = history!()

    for source <- [
          %{host_id: other.host_id, event_id: foreign["event_id"], revision: 2},
          %{host_id: access.host_id, event_id: Ecto.UUID.generate(), revision: 2},
          %{host_id: access.host_id, event_id: e["event_id"], revision: 1}
        ] do
      attrs = put_in(selection(access, e), ["summaries", Access.at(0), "sources"], [source])

      assert {:error, :invalid_evidence} =
               Distillation.authorize_summaries(access.host_id, access.account, attrs)
    end

    assert repo().aggregate(DistillationTask, :count, :id) == 0
    assert no_memory_events?()
    refute_received {:model_request, _}
  end

  test "R8: command echoes and extra quotation fields never enter summaries, jobs, logs or Memory" do
    {access, e} = history!(command: "printf synthetic-private-marker")

    attrs =
      put_in(
        selection(access, e),
        ["summaries", Access.at(0), "summary"],
        "The approved workflow was #{e["command"]} and then review."
      )

    log =
      capture_log(fn ->
        assert {:error, :unsafe_public_text} =
                 Distillation.authorize_summaries(access.host_id, access.account, attrs)

        quoted = put_in(selection(access, e), ["summaries", Access.at(0), "quote"], e["command"])

        assert {:error, :invalid_summary} =
                 Distillation.authorize_summaries(access.host_id, access.account, quoted)
      end)

    refute log =~ "synthetic-private-marker"
    assert repo().aggregate(Evidence, :count, :id) == 0
    assert repo().aggregate(Record, :count, :id) == 0
    assert no_memory_events?()
    refute_received {:model_request, _}
  end

  test "R8: model output cannot smuggle a command or another task's evidence into a candidate" do
    {access, e} = history!(command: "printf synthetic-model-leak-marker")
    other = select!(access, e)
    {:ok, review} = Distillation.review(access.host_id, access.account, other["id"])
    foreign_id = hd(review["evidence"])["id"]

    for reply <- [
          fn request ->
            change_proposal(
              request,
              "content",
              "The approved reusable procedure is #{e["command"]} followed by final verification."
            )
          end,
          fn request -> change_proposal(request, "evidence_ids", [foreign_id]) end,
          fn request -> change_proposal(request, "source_event_ids", [e["event_id"]]) end
        ] do
      model!(reply)
      task = select!(access, e)
      log = capture_log(fn -> assert :ok = run(authorize!(access, task)) end)
      refute log =~ "synthetic-model-leak-marker"
      assert candidates!(access, task) == []
    end

    assert repo().aggregate(Record, :count, :id) == 0
    assert no_memory_events?()
  end

  test "no proposal is valid, and rejected candidates do not publish" do
    {access, e} = history!()
    model!(fn _ -> {:ok, %{"candidates" => []}} end)
    task = select!(access, e)
    assert :ok = run(authorize!(access, task))

    assert {:ok, %{"status" => "empty", "candidates" => []}} =
             Distillation.review(access.host_id, access.account, task["id"])

    model!(&proposal/1)
    another = select!(access, e)
    assert :ok = run(authorize!(access, another))
    [candidate] = candidates!(access, another)

    assert {:ok, %{"status" => "rejected"}} =
             Distillation.reject(
               access.host_id,
               access.account,
               candidate["id"],
               candidate["digest"]
             )

    assert {:error, :invalid_candidate} = confirm(access, candidate)
    assert repo().aggregate(Record, :count, :id) == 0
  end

  test "an exit-code-only basis and model worklogs never pass the admission gate" do
    {access, e} = history!()
    attrs = put_in(selection(access, e), ["summaries", Access.at(0), "basis"], "exit_code_zero")

    assert {:error, :invalid_summary} =
             Distillation.authorize_summaries(access.host_id, access.account, attrs)

    model!(&change_proposal(&1, "kind", "worklog"))
    task = select!(access, e)
    assert :ok = run(authorize!(access, task))
    assert candidates!(access, task) == []
    assert repo().aggregate(Record, :count, :id) == 0
  end

  test "expired model authorization makes no request, and expired evidence cannot publish" do
    {access, e} = history!()
    task = select!(access, e)
    authorized = authorize!(access, task)
    expire!(task["id"], :model_expires_at)
    assert :ok = run(authorized)
    refute_received {:model_request, _}

    another = select!(access, e)
    assert :ok = run(authorize!(access, another))
    [candidate] = candidates!(access, another)
    expire!(another["id"], :expires_at)
    assert {:error, :task_unavailable} = confirm(access, candidate)
    assert repo().aggregate(Record, :count, :id) == 0
  end

  test "a source revoked during the model request discards the response and cannot be restored by regrant" do
    {access, e} = history!()
    task = select!(access, e)
    authorized = authorize!(access, task)

    model!(fn request ->
      assert :ok = ShellHistory.revoke(access.host_id, access.account)
      proposal(request)
    end)

    assert :ok = run(authorized)
    assert repo().aggregate(Candidate, :count, :id) == 0
    assert repo().get!(DistillationTask, task["id"]).status == "invalidated"
    renewed = grant!(group_id: access.group_id, host_id: access.host_id, account: access.account)
    assert renewed.generation != access.generation
    assert {:error, :forbidden} = manually_authorize(renewed, task, authorization(task))
    assert repo().aggregate(Record, :count, :id) == 0
  end

  test "authorization expiring in flight cannot commit a candidate" do
    {access, e} = history!()
    task = select!(access, e)

    model!(fn request ->
      expire!(task["id"], :model_expires_at)
      proposal(request)
    end)

    assert :ok = run(authorize!(access, task))
    assert repo().aggregate(Candidate, :count, :id) == 0
    assert repo().aggregate(Record, :count, :id) == 0
  end

  test "source deletion before confirmation invalidates candidates and clears private references" do
    {access, e} = history!()
    task = select!(access, e)
    assert :ok = run(authorize!(access, task))
    [candidate] = candidates!(access, task)
    delete!(access, e)
    assert {:error, :task_unavailable} = confirm(access, candidate)
    assert repo().aggregate(Source, :count, :id) == 0
    assert repo().one!(Evidence).summary == nil
    assert repo().one!(Candidate).payload == %{}
    assert repo().aggregate(Record, :count, :id) == 0
  end

  test "independent confirmed support keeps a memory until its last evidence is removed" do
    {access, first} = history!()
    second = event(2, "printf synthetic-independent-verification")
    push!(access, [second])

    first_candidate = ready!(access, first)
    assert {:ok, published} = confirm(access, first_candidate)
    second_candidate = ready!(access, second)
    assert {:ok, repeated} = confirm(access, second_candidate)
    assert published["memory_record_id"] == repeated["memory_record_id"]

    delete!(access, first)
    assert repo().get!(Record, published["memory_record_id"]).status == "active"
    delete!(access, second)
    assert repo().get!(Record, published["memory_record_id"]).status == "forgotten"
    assert repo().aggregate(Record, :count, :id) == 1
  end

  test "a duplicate's review requirement survives withdrawal of the original support first" do
    assert_manual_review(:original_first)
  end

  test "a duplicate's review requirement survives withdrawal of the duplicate support first" do
    assert_manual_review(:duplicate_first)
  end

  test "revoke does not delete a pre-existing human memory or overwrite a conflicting fact" do
    {access, e} = history!()
    {:ok, user} = Records.remember(memory_attrs("procedure", @content))
    candidate = ready!(access, e)
    assert {:ok, duplicate} = confirm(access, candidate)
    assert duplicate["memory_record_id"] == user.id

    delete!(access, e)
    assert repo().get!(Record, user.id).status == "active"
    assert repo().get!(Record, user.id).updated_at == user.updated_at
    assert repo().get!(Candidate, candidate["id"]).withdrawal_status == "review_required"

    other = event(2)
    push!(access, [other])

    {:ok, human_fact} =
      Records.remember(
        memory_attrs(
          "fact",
          "The owner requires the previous, independently confirmed release procedure."
        )
      )

    model!(&change_proposal(&1, "kind", "fact"))
    conflict = ready!(access, other)
    assert {:ok, %{"status" => "conflict"}} = confirm(access, conflict)
    assert repo().get!(Record, human_fact.id).status == "active"
    assert repo().get!(Record, human_fact.id).updated_at == human_fact.updated_at
  end

  test "changed or manually forgotten published records are never restored or overwritten" do
    {access, e} = history!()
    candidate = ready!(access, e)
    assert {:ok, published} = confirm(access, candidate)
    record = repo().get!(Record, published["memory_record_id"])

    repo().update!(
      Ecto.Changeset.change(record,
        content:
          "The owner edited this procedure after reviewing additional independent evidence."
      )
    )

    delete!(access, e)
    assert repo().get!(Record, record.id).status == "active"
    assert repo().get!(Candidate, candidate["id"]).withdrawal_status == "review_required"

    {:ok, _} = Records.forget(record.id, "explicit human forget")
    second = event(2)
    push!(access, [second])
    edited = repo().get!(Record, record.id).content
    model!(&change_proposal(&1, "content", edited))
    repeated = ready!(access, second)

    assert {:ok, %{"status" => "conflict", "reason" => "previously_withdrawn"}} =
             confirm(access, repeated)

    assert repo().aggregate(Record, :count, :id) == 1
    assert repo().get!(Record, record.id).status == "forgotten"
  end

  test "bounded failure stores only a reason code and disabling distillation blocks publication" do
    {access, e} = history!()
    task = select!(access, e)
    model!(fn _ -> raise "synthetic-model-error-content-must-not-be-logged" end)
    authorized = authorize!(access, task, 1)

    log =
      capture_log(fn ->
        for _ <- 1..3, do: assert(:ok = run(authorized))
      end)

    refute log =~ "synthetic-model-error-content"
    assert_received {:model_request, _}
    refute_received {:model_request, _}
    assert repo().get!(DistillationTask, task["id"]).calls_used == 1
    assert repo().aggregate(Record, :count, :id) == 0

    model!(&proposal/1)
    candidate = ready!(access, e)

    Application.put_env(:backplane_memory, :shell_history_distillation,
      enabled: false,
      model: "synthetic-model"
    )

    assert {:error, :disabled} = confirm(access, candidate)
    assert repo().aggregate(Record, :count, :id) == 0
  end

  defp assert_manual_review(order) do
    {access, first} = history!()
    second = event(2, "printf synthetic-independent-verification")
    push!(access, [second])

    owner = ready!(access, first)

    assert {:ok, %{"memory_record_id" => id, "withdraw_if_unsupported" => true}} =
             confirm(access, owner)

    assert {:error, :confirmation_conflict} = confirm(access, owner, false)

    duplicate = ready!(access, second)

    assert {:ok, %{"memory_record_id" => ^id, "withdraw_if_unsupported" => false} = reply} =
             confirm(access, duplicate, false)

    assert {:ok, ^reply} = confirm(access, duplicate, false)
    assert {:error, :confirmation_conflict} = confirm(access, duplicate, true)

    {earlier, later, last} =
      case order do
        :original_first -> {first, second, duplicate}
        :duplicate_first -> {second, first, owner}
      end

    delete!(access, earlier)
    assert repo().get!(Record, id).status == "active"
    delete!(access, later)
    assert repo().get!(Record, id).status == "active"
    assert repo().get!(Candidate, last["id"]).withdrawal_status == "review_required"
  end

  defp grant!(opts \\ []) do
    attrs = %{
      group_id: Keyword.get(opts, :group_id, Ecto.UUID.generate()),
      host_id: Keyword.get(opts, :host_id, "p2-host-" <> Ecto.UUID.generate()),
      account: Keyword.get(opts, :account, "synthetic-owner"),
      permissions: Keyword.get(opts, :permissions, [:push, :pull, :distill, :agent]),
      expires_at: DateTime.add(DateTime.utc_now(), 3_600, :second)
    }

    {:ok, access} = ShellHistory.grant(attrs)
    access
  end

  defp history!(opts \\ []) do
    access = grant!()
    e = event(1, Keyword.get(opts, :command, "printf synthetic-history-check"))
    push!(access, [e])
    {access, e}
  end

  defp event(seq, command \\ "printf synthetic-history-check") do
    %{
      "event_id" => Ecto.UUID.generate(),
      "revision" => 2,
      "shell" => "bash",
      "session_id" => "synthetic-session",
      "seq" => seq,
      "source" => "live",
      "command" => command,
      "occurred_at" => System.system_time(:second),
      "exit_code" => 0
    }
  end

  defp push!(access, events) do
    assert {:ok, _} =
             ShellHistory.request(access.host_id, "shell_history_push", %{
               "account" => access.account,
               "generation" => access.generation,
               "group_id" => access.group_id,
               "events" => events
             })
  end

  defp delete!(access, e) do
    push!(access, [
      %{"event_id" => e["event_id"], "revision" => e["revision"] + 1, "deleted" => true}
    ])
  end

  defp selection(access, e) do
    %{
      "request_key" => Ecto.UUID.generate(),
      "expires_at" => DateTime.add(DateTime.utc_now(), 1_800, :second),
      "subjects" => [%{"type" => "repo", "key" => "synthetic/repo"}],
      "property" => "release_workflow",
      "summaries" => [
        %{
          "public" => true,
          "summary" => @summary,
          "version" => 1,
          "basis" => "user_confirmation",
          "validation" => @validation,
          "sources" => [%{host_id: access.host_id, event_id: e["event_id"], revision: 2}]
        }
      ]
    }
  end

  defp select!(access, e) do
    assert {:ok, task} =
             Distillation.authorize_summaries(
               access.host_id,
               access.account,
               selection(access, e)
             )

    task
  end

  defp authorization(task, calls \\ 2) do
    %{
      "task_digest" => task["digest"],
      "expected_version" => task["model_authorization_version"],
      "model" => "synthetic-model",
      "max_calls" => calls,
      "expires_at" => DateTime.add(DateTime.utc_now(), 900, :second)
    }
  end

  defp authorize!(access, task, calls \\ 2) do
    assert {:ok, authorized} = manually_authorize(access, task, authorization(task, calls))
    authorized
  end

  defp manually_authorize(access, task, attrs) do
    Styx.Testing.with_testing_mode(:manual, fn ->
      Distillation.authorize_model(access.host_id, access.account, task["id"], attrs)
    end)
  end

  defp run(task) do
    Worker.perform(%Styx.Job{
      args: %{
        "task_id" => task["id"],
        "authorization_version" => task["model_authorization_version"]
      }
    })
  end

  defp candidates!(access, task) do
    assert {:ok, review} = Distillation.review(access.host_id, access.account, task["id"])
    review["candidates"]
  end

  defp ready!(access, e) do
    task = select!(access, e)
    assert :ok = run(authorize!(access, task))
    [candidate] = candidates!(access, task)
    candidate
  end

  defp confirm(access, candidate, withdraw \\ true) do
    Distillation.confirm(access.host_id, access.account, candidate["id"], %{
      "digest" => candidate["digest"],
      "publish_publicly" => true,
      "withdraw_if_unsupported" => withdraw
    })
  end

  defp model!(fun) do
    owner = self()

    Application.put_env(:backplane_memory, :shell_history_distillation_test_reply, fn request ->
      send(owner, {:model_request, request})
      fun.(request)
    end)
  end

  defp proposal(request) do
    {:ok,
     %{
       "candidates" => [
         %{
           "kind" => "procedure",
           "title" => "Verified release checks",
           "content" => @content,
           "evidence_ids" => [hd(request.evidence)["id"]]
         }
       ]
     }}
  end

  defp change_proposal(request, field, value) do
    {:ok, response} = proposal(request)
    {:ok, put_in(response, ["candidates", Access.at(0), field], value)}
  end

  defp memory_attrs(kind, content) do
    %{
      "kind" => kind,
      "content" => content,
      "writer" => "user",
      "subjects" => [%{"type" => "repo", "key" => "synthetic/repo"}],
      "property" => "release_workflow"
    }
  end

  defp expire!(id, field) do
    repo().update_all(from(t in DistillationTask, where: t.id == ^id),
      set: [{field, DateTime.add(DateTime.utc_now(), -1, :second)}]
    )
  end

  defp no_memory_events? do
    %{rows: [[count]]} = repo().query!("SELECT count(*) FROM bpm_events", [], log: false)
    count == 0
  end
end
