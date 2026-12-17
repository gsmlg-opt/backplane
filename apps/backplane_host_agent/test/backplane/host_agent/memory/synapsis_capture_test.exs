defmodule Backplane.HostAgent.Memory.SynapsisCaptureTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Backplane.HostAgent.Memory.{CaptureSupervisor, CaptureUploader, Hooks}
  alias Backplane.HostAgent.Memory.Spool.Turso, as: Spool
  alias Backplane.HostAgent.MemoryRouter
  alias Backplane.Memory.Ingest.EventValidator

  @moduletag :tmp_dir

  defmodule ChannelProvider do
    def channel, do: :persistent_term.get({__MODULE__, :channel}, nil)
  end

  defmodule AcceptingChannel do
    def push(channel, "memory_events", payload) do
      send(channel, {:memory_events, payload})

      {:ok,
       %{
         "batch_id" => payload["batch_id"],
         "results" =>
           Enum.map(payload["events"], &%{"event_id" => &1["event_id"], "status" => "accepted"})
       }}
    end
  end

  setup do
    previous_runtime = Application.get_env(:backplane_host_agent, :capture_runtime)
    :persistent_term.put({ChannelProvider, :channel}, nil)

    on_exit(fn ->
      :persistent_term.erase({ChannelProvider, :channel})

      if previous_runtime,
        do: Application.put_env(:backplane_host_agent, :capture_runtime, previous_runtime),
        else: Application.delete_env(:backplane_host_agent, :capture_runtime)
    end)
  end

  test "four HTTP hooks survive restart and upload once with their provenance", %{tmp_dir: dir} do
    assert %{hook_count: 4, hooks: hooks} = Hooks.inventory("synapsis")
    assert Enum.sort(hooks) == Enum.sort(Enum.map(sources(), &elem(&1, 0)))
    verify_delivery(dir, "synapsis", sources())
  end

  test "all nine Sigma hooks survive restart, repeated boundaries and a fresh lifecycle", %{
    tmp_dir: dir
  } do
    assert %{status: :supported, hook_count: 9, hooks: hooks} = Hooks.inventory("sigma")
    [start, prompt, tool, finish] = sources()
    {_, common} = start
    session = "f144128c99c04c6f8340622deaf55bdc"
    child = %{"child_session_id" => "runtime:child", "parent_session_id" => "journal:parent"}

    boundaries =
      for {hook, payload} <- [
            {"subagent-start", child},
            {"pre-compact", %{"trigger" => "auto"}},
            {"post-compact", %{"trigger" => "auto"}},
            {"stop", %{"turn_id" => "turn:1"}},
            {"pre-compact", %{"trigger" => "manual"}},
            {"post-compact", %{"trigger" => "manual"}},
            {"stop", %{"turn_id" => "turn:2"}},
            {"subagent-stop", child}
          ] do
        {hook, %{common | "event_id" => Ecto.UUID.generate(), "payload" => payload}}
      end

    events =
      for {hook, source} <- [start, prompt, tool] ++ boundaries ++ [finish] do
        source = source |> Map.delete("agent_id") |> Map.put("session_id", session)
        {hook, source}
      end

    assert Enum.sort(hooks) == events |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()
    verify_delivery(dir, "sigma", events)
  end

  test "Sigma boundaries have closed payloads and are unavailable to Synapsis" do
    {_, source} = hd(sources())
    runtime = %{host_id: "trusted-host"}
    child = %{"child_session_id" => "runtime:child", "parent_session_id" => "journal:parent"}

    for {hook, payload} <- [
          {"pre-compact", %{"trigger" => "other"}},
          {"post-compact", %{"trigger" => "auto", "summary" => "private"}},
          {"subagent-start", Map.delete(child, "child_session_id")},
          {"subagent-stop", %{child | "parent_session_id" => source["session_id"]}},
          {"subagent-start", %{child | "child_session_id" => String.duplicate("a", 513)}},
          {"subagent-stop", Map.put(child, "instructions", "private")},
          {"stop", %{"turn_id" => " "}},
          {"stop", %{"turn_id" => String.duplicate("a", 4097)}},
          {"stop", %{"turn_id" => "turn", "continue" => true}}
        ] do
      invalid = %{source | "payload" => payload}
      assert {:error, {:malformed, [:payload]}} = Hooks.normalize("sigma", hook, invalid, runtime)
      assert {:error, :unsupported_hook} = Hooks.normalize("synapsis", hook, invalid, runtime)
    end
  end

  test "Sigma accepts opaque sessions but rejects spoofed hosts and malformed identities" do
    {hook, source} = hd(sources())
    source = Map.put(source, "session_id", "journal:opaque")
    runtime = %{host_id: "trusted-host"}

    assert {:ok, %{agent_id: "Rikka", session_id: "journal:opaque"}} =
             Hooks.normalize("sigma", hook, source, runtime)

    for invalid <- [
          Map.put(source, "host_id", "spoof"),
          Map.put(source, "event_id", "bad"),
          Map.put(source, "session_id", " "),
          Map.put(source, "session_id", String.duplicate("x", 513))
        ] do
      assert {:error, {:malformed, [:payload]}} = Hooks.normalize("sigma", hook, invalid, runtime)
    end
  end

  defp verify_delivery(dir, integration, sources) do
    clock = start_supervised!({Agent, fn -> ~U[2026-11-19 08:00:00Z] end})
    suffix = System.unique_integer([:positive])
    spool = :"synapsis_spool_#{suffix}"
    uploader = :"synapsis_uploader_#{suffix}"

    config = %{
      enabled: true,
      db_path: Path.join(dir, "capture.db"),
      host_id: "trusted-host",
      name: :"synapsis_capture_#{suffix}",
      spool_name: spool,
      uploader_name: uploader,
      channel_provider: ChannelProvider,
      channel_module: AcceptingChannel,
      upload_interval_ms: 0,
      clock: fn -> Agent.get(clock, & &1) end
    }

    {:ok, supervisor} = CaptureSupervisor.start_link(config)

    for {hook, source} <- sources do
      assert %{"status" => "accepted", "event_id" => event_id} =
               post_hook(hook, source, 202, integration)

      assert event_id == source["event_id"]

      assert %{"status" => "duplicate", "event_id" => ^event_id} =
               post_hook(hook, source, 202, integration)
    end

    count = length(sources)
    assert %{pending_depth: ^count} = Spool.stats(spool)
    Supervisor.stop(supervisor)
    {:ok, restarted} = CaptureSupervisor.start_link(config)

    :persistent_term.put({ChannelProvider, :channel}, self())
    send(Process.whereis(uploader), :drain)

    assert_receive {:memory_events, %{"protocol" => "host_events.v1", "events" => events}}, 1_000
    assert %{connection_state: :connected} = CaptureUploader.status(Process.whereis(uploader))
    assert %{pending_depth: 0} = Spool.stats(spool)
    assert Enum.map(events, & &1["sequence"]) == Enum.to_list(1..count)

    for {event, {hook, source}} <- Enum.zip(events, sources) do
      assert event["integration"] == integration
      assert event["client_id"] == integration
      assert event["host_id"] == "trusted-host"
      assert event["agent_id"] == Map.get(source, "agent_id", integration)
      assert event["event_id"] == source["event_id"]
      assert event["session_id"] == source["session_id"]
      assert event["parent_session_id"] == source["payload"]["parent_session_id"]
      assert event["event_type"] == event_type(hook)
      assert event["project"] == source["cwd"]
      assert event["payload"]["hook"] == hook
      assert event["payload"]["source"] == source
      assert {:ok, _validated} = EventValidator.validate(event)
    end

    Agent.update(clock, &DateTime.add(&1, 61, :second))
    send(Process.whereis(spool), :compact_acknowledged)
    assert %{pending_depth: 0} = Spool.stats(spool)

    Supervisor.stop(restarted)
    {:ok, after_delivery} = CaptureSupervisor.start_link(config)

    for {hook, source} <- sources do
      assert %{"status" => "duplicate", "event_id" => event_id} =
               post_hook(hook, source, 202, integration)

      assert event_id == source["event_id"]
    end

    {prompt_hook, prompt_source} = Enum.at(sources, 1)

    assert %{"error" => "capture identity collision"} =
             post_hook(
               prompt_hook,
               Map.put(prompt_source, "event_id", "3c330d38-f351-4aa6-9c77-3914f3e93c20"),
               400,
               integration
             )

    assert %{pending_depth: 0} = Spool.stats(spool)
    send(Process.whereis(uploader), :drain)
    assert %{connection_state: :connected} = CaptureUploader.status(Process.whereis(uploader))
    refute_receive {:memory_events, _}, 50

    for {hook, source} <- [hd(sources), List.last(sources)] do
      reopened = Map.put(source, "event_id", Ecto.UUID.generate())
      assert %{"status" => "accepted"} = post_hook(hook, reopened, 202, integration)
      assert %{"status" => "duplicate"} = post_hook(hook, reopened, 202, integration)
    end

    assert %{pending_depth: 2} = Spool.stats(spool)
    Supervisor.stop(after_delivery)
  end

  defp event_type("session-start"), do: "agent.session.started"
  defp event_type("user-prompt-submit"), do: "agent.prompt.submitted"
  defp event_type("post-tool-use"), do: "agent.tool.completed"
  defp event_type("pre-compact"), do: "agent.context.pre_compact"
  defp event_type("post-compact"), do: "agent.context.post_compact"
  defp event_type("subagent-start"), do: "agent.subagent.started"
  defp event_type("subagent-stop"), do: "agent.subagent.stopped"
  defp event_type("stop"), do: "agent.turn.stopped"
  defp event_type("session-end"), do: "agent.session.ended"

  test "a durable session can reopen and still deduplicate its older lifecycle events", %{
    tmp_dir: dir
  } do
    clock = start_supervised!({Agent, fn -> ~U[2026-11-19 08:00:00Z] end})
    suffix = System.unique_integer([:positive])
    spool = :"synapsis_reopen_spool_#{suffix}"
    host_id = "trusted-host"

    {:ok, supervisor} =
      CaptureSupervisor.start_link(%{
        enabled: true,
        db_path: Path.join(dir, "capture.db"),
        host_id: host_id,
        name: :"synapsis_reopen_capture_#{suffix}",
        spool_name: spool,
        uploader_name: :"synapsis_reopen_uploader_#{suffix}",
        channel_provider: ChannelProvider,
        upload_interval_ms: 0,
        clock: fn -> Agent.get(clock, & &1) end
      })

    original =
      Enum.filter(sources(), fn {hook, _} -> hook in ["session-start", "session-end"] end)

    for {hook, source} <- original do
      session = source["session_id"]
      old_key = "synapsis:#{session}:#{hook}:#{session}"
      assert {:ok, attrs} = Hooks.normalize("synapsis", hook, source, %{host_id: host_id})
      assert {:ok, _} = Spool.append(spool, %{attrs | idempotency_key: old_key})
      assert %{"status" => "duplicate", "idempotency_key" => ^old_key} = post_hook(hook, source)
    end

    assert :ok =
             Spool.acknowledge(
               spool,
               Enum.map(original, fn {_, source} -> source["event_id"] end)
             )

    Agent.update(clock, &DateTime.add(&1, 61, :second))
    send(Process.whereis(spool), :compact_acknowledged)

    for {hook, source} <- original do
      event_id = source["event_id"]
      session = source["session_id"]
      old_key = "synapsis:#{session}:#{hook}:#{session}"

      assert {:ok, %{state: :acknowledged, acknowledged: true, reason: nil}} ==
               Spool.event_status(spool, event_id)

      assert %{"status" => "duplicate", "idempotency_key" => ^old_key} = post_hook(hook, source)

      reopened = %{
        source
        | "event_id" => String.replace_prefix(event_id, "2c", "3c"),
          "timestamp" => "2026-11-19T08:02:00Z"
      }

      new_id = reopened["event_id"]
      new_key = "synapsis:#{session}:#{hook}:#{new_id}"

      assert %{"status" => "accepted", "event_id" => ^new_id, "idempotency_key" => ^new_key} =
               post_hook(hook, reopened)

      assert %{"status" => "duplicate", "event_id" => ^new_id} = post_hook(hook, reopened)

      assert %{"error" => "capture identity collision"} =
               post_hook(hook, %{source | "timestamp" => reopened["timestamp"]}, 400)
    end

    assert %{pending_depth: 2} = Spool.stats(spool)
    Supervisor.stop(supervisor)
  end

  defp post_hook(hook, source, expected_status \\ 202, integration \\ "synapsis") do
    response =
      :post
      |> conn("/capture/v1/hooks/#{integration}/#{hook}", Formata.JSON.encode!(source))
      |> put_req_header("content-type", "application/json")
      |> then(&MemoryRouter.call(&1, MemoryRouter.init([])))

    assert response.status == expected_status
    Formata.JSON.decode!(response.resp_body)
  end

  defp sources do
    common = %{
      "schema_version" => "1.0",
      "session_id" => "a214a528-03cf-4338-b184-851bd5f94cd2",
      "cwd" => "/workspace/backplane",
      "timestamp" => "2026-11-19T08:00:00Z",
      "agent_id" => "Rikka"
    }

    [
      {"session-start", %{}},
      {"user-prompt-submit",
       %{"message_id" => "accepted-input", "content" => "capture this turn"}},
      {"post-tool-use",
       %{
         "tool_call_id" => "native-call",
         "tool_name" => "read_file",
         "is_error" => false,
         "result" => %{"content" => "public result"}
       }},
      {"session-end", %{"reason" => "normal"}}
    ]
    |> Enum.with_index(1)
    |> Enum.map(fn {{hook, payload}, index} ->
      event_id = "2c330d38-f351-4aa6-9c77-3914f3e93c2#{index}"
      {hook, Map.merge(common, %{"event_id" => event_id, "payload" => payload})}
    end)
  end
end
