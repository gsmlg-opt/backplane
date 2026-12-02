defmodule Backplane.MCP.DiagnosticsDispatchTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Backplane.Diagnostics.{Events, Issues, Projector, Reports, ReportScheduler, Sources}
  alias Backplane.DiagnosticsClient.{Context, Receipt, Reporter}
  alias Backplane.MCP.Dispatch
  alias Backplane.Observability.Context, as: ProxyContext
  alias Backplane.Registry.ToolRegistry
  alias Backplane.Repo

  setup tags do
    BackplaneDataCase.setup_sandbox(Repo, tags)
    source = "dispatch-#{Ecto.UUID.generate()}"

    %{rows: [[id]]} =
      Repo.query!(
        "INSERT INTO skill_hosts (name, inserted_at, updated_at) VALUES ($1, NOW(), NOW()) RETURNING id",
        [source]
      )

    host = Ecto.UUID.load!(id)
    assert {:ok, _} = Sources.register(host, %{id: source, application: source})
    parent = self()

    start_supervised!(
      {Reporter,
       application: source,
       source_id: source,
       interval_ms: 10,
       send_batch: fn batch ->
         reply = Events.ingest(host, batch["batch_id"], batch["events"])
         send(parent, {:delivered, batch["events"]})
         {:ok, Receipt.response(:local, batch["batch_id"], reply["receipts"])}
       end}
    )

    on_exit(fn -> ToolRegistry.deregister_managed("diagnostic_fixture") end)
    %{source: source}
  end

  test "captures original exceptions at both managed handler boundaries and projects each call once",
       ctx do
    register("one", fn _args -> raise ArgumentError, "controlled one-arity failure" end)
    register("two", fn _args, _auth -> raise ArgumentError, "controlled two-arity failure" end)
    observability = %{context: ProxyContext.root(request_id: "mcp-request")}

    for tool <- ~w(one two) do
      name = "diagnostic_fixture::" <> tool

      result =
        Context.with_context(
          %{
            "subject" => %{
              "run_id" => "run",
              "attempt_id" => tool,
              "tool_invocation_id" => "native-#{tool}"
            },
            "correlation" => %{"occurrence_hint" => "native-failure-#{tool}"}
          },
          fn -> Dispatch.call_tool(name, %{}, %{}, observability) end
        )

      assert {:error, message} = result

      assert message ==
               "Managed tool #{name} failed: controlled #{if tool == "one", do: "one", else: "two"}-arity failure"

      assert_receive {:delivered, [entry]}, 1_000
      event = entry["event"]
      assert event["event_type"] == "exception"
      assert event["evidence"]["exception"]["type"] == "ArgumentError"

      assert [%{"module" => "Backplane.MCP.DiagnosticsDispatchTest"} | _] =
               event["evidence"]["exception"]["stack"]

      assert event["quality"]["stack"] == "available"

      assert %{"operation_id" => ^name, "run_id" => "run", "attempt_id" => ^tool} =
               event["subject"]

      assert event["subject"]["tool_invocation_id"] == "native-#{tool}"
      assert event["correlation"]["occurrence_hint"] == "native-failure-#{tool}"
      assert event["correlation"]["request_id"] == "mcp-request"
      assert event["correlation"]["trace_id"] == observability.context.trace_id
      row = Repo.get_by!(Events.Event, source_id: ctx.source, event_id: event["event_id"])
      assert {:ok, :processed} = Projector.project(row.id)
      assert {:ok, :refreshed} = ReportScheduler.drain_once()
      refute_receive {:delivered, _}, 30
    end

    issues = Issues.list()
    assert Enum.sum(Enum.map(issues, & &1.occurrence_count)) == 2

    assert Repo.aggregate(from(row in Events.Event, where: row.source_id == ^ctx.source), :count) ==
             2

    assert Enum.all?(issues, &match?(%Reports.Report{}, Reports.get(&1.id)))
    assert Enum.all?(issues, &(&1.category == "software_defect"))
  end

  test "ordinary managed failures and MCP isError retain an unknown tool failure classification",
       ctx do
    register("ordinary", fn _args -> {:error, "expected rejection"} end)
    register("is_error", fn _args -> {:ok, %{"isError" => true, "content" => []}} end)

    for tool <- ~w(ordinary is_error) do
      result = Dispatch.call_tool("diagnostic_fixture::" <> tool, %{})

      assert if(tool == "ordinary",
               do: match?({:error, _}, result),
               else: match?({:ok, _}, result)
             )

      assert_receive {:delivered, [entry]}, 1_000
      event = entry["event"]
      assert event["event_type"] == "tool_attempt"
      assert event["result"]["outcome"] == "failure"
      assert event["result"]["error_class"] == "unknown"
      row = Repo.get_by!(Events.Event, source_id: ctx.source, event_id: event["event_id"])
      assert {:ok, :processed} = Projector.project(row.id)
    end

    assert Issues.list() == []
  end

  test "successful tools, diagnostics tools and an unavailable Reporter preserve caller behavior" do
    register("success", fn args -> {:ok, args} end)

    assert {:ok, %{"value" => "ok"}} =
             Dispatch.call_tool("diagnostic_fixture::success", %{"value" => "ok"})

    register("struct_result", fn _ -> {:ok, %URI{scheme: "fixture"}} end)

    assert {:ok, %URI{scheme: "fixture"}} =
             Dispatch.call_tool("diagnostic_fixture::struct_result", %{})

    refute_receive {:delivered, _}, 30

    ToolRegistry.register_managed("diagnostics", [
      %{
        name: "diagnostics::fixture_failure",
        description: "Fixture",
        input_schema: %{"type" => "object"},
        handler: fn _ -> raise "internal failure" end
      }
    ])

    on_exit(fn -> :ets.delete(:backplane_tools, "diagnostics::fixture_failure") end)

    assert {:error, "Managed tool diagnostics::fixture_failure failed: internal failure"} =
             Dispatch.call_tool("diagnostics::fixture_failure", %{})

    refute_receive {:delivered, _}, 30
    :ets.delete(:backplane_tools, "diagnostics::fixture_failure")

    stop_supervised!(Reporter)
    register("disabled", fn _ -> raise "disabled reporter" end)

    assert {:error, "Managed tool diagnostic_fixture::disabled failed: disabled reporter"} =
             Dispatch.call_tool("diagnostic_fixture::disabled", %{})
  end

  test "diagnostic context extraction cannot replace a managed handler result" do
    register("bad_context", fn _args -> raise "handler failed" end)

    assert {:error, "Managed tool diagnostic_fixture::bad_context failed: handler failed"} =
             Context.with_context(%{"subject" => "unavailable"}, fn ->
               Dispatch.call_tool("diagnostic_fixture::bad_context", %{})
             end)
  end

  defp register(tool, handler) do
    ToolRegistry.register_managed("diagnostic_fixture", [
      %{
        name: "diagnostic_fixture::" <> tool,
        description: "Fixture",
        input_schema: %{"type" => "object"},
        handler: handler
      }
    ])
  end
end
