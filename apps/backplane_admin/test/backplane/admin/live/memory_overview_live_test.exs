defmodule Backplane.Admin.MemoryOverviewLiveTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.Memory.{Distillation, Events, Record, Records}
  alias Backplane.Memory.Embedding.{CircuitBreaker, Profile}
  alias Backplane.Memory.Projections.ProjectedSession
  alias Backplane.Repo

  setup do
    snapshot = :ets.tab2list(:backplane_settings)
    CircuitBreaker.reset()

    on_exit(fn ->
      :ets.delete_all_objects(:backplane_settings)
      :ets.insert(:backplane_settings, snapshot)
      CircuitBreaker.reset()
    end)

    :ok
  end

  defp seed(status) do
    now = DateTime.utc_now()

    Backplane.Repo.insert!(%Distillation{
      subject_id: "ov-#{status}-#{System.unique_integer([:positive])}",
      status: status,
      mode: "distill",
      last_error: "boom",
      due_at: now,
      inserted_at: now,
      updated_at: now
    })
  end

  test "no distillation alerts without failures", %{conn: conn} do
    {:ok, view, _} = live_with_sandbox(conn, "/memory")
    refute has_element?(view, "#memory-distill-failed")
    refute has_element?(view, "#memory-distill-blocked")
  end

  test "failed and blocked rows raise alerts", %{conn: conn} do
    seed("failed")
    seed("blocked")
    {:ok, view, _} = live_with_sandbox(conn, "/memory")

    assert has_element?(
             view,
             "#memory-distill-failed",
             "1 session failed to distill. See the Sessions page."
           )

    assert has_element?(
             view,
             "#memory-distill-blocked",
             "1 session is blocked from distilling. See the Sessions page."
           )
  end

  test "separates captures, historical inventory, compatible vectors, real requests and missing jobs",
       %{conn: conn} do
    now = DateTime.utc_now()
    {:ok, _} = Backplane.Settings.Credentials.store("overview-cred", "synthetic", "llm")

    {:ok, %{model: model}} =
      Backplane.Embedding.create_provider_with_model(%{
        "name" => "overview",
        "credential" => "overview-cred",
        "enabled" => true,
        "model_enabled" => true,
        "model" => "demo",
        "base_url" => "https://example.invalid/v1"
      })

    :ok = Backplane.Embedding.set_dimensions(model, nil, 2)
    :ets.insert(:backplane_settings, {"memory.embed_model", "overview/demo"})
    :ets.insert(:backplane_settings, {"memory.llm_model", "missing/agent"})
    profile = Profile.current()
    for _ <- 1..5, do: CircuitBreaker.record_failure(profile)

    for {key, vector} <- [{profile.key, [1, 0]}, {"different", [1, 0]}, {profile.key, [1, 0, 0]}] do
      Repo.insert!(%Record{
        kind: "note",
        writer: "agent",
        content: "private memory",
        observed_at: now,
        embedding_key: key,
        embedding: Pgvector.new(vector)
      })
    end

    Repo.insert!(%Record{
      kind: "fact",
      writer: "host_collector",
      content: "private inventory",
      observed_at: now
    })

    {:ok, row} = Records.remember(%{"writer" => "agent", "content" => "private forgotten"})
    {:ok, _} = Records.forget(row.id, "retired")

    for type <- ["host.snapshot.collected", "agent.prompt.submitted", "agent.session.abandoned"] do
      {:ok, _} =
        Events.append(%{
          stream_id: "overview-events",
          session_id: "overview-sess",
          agent_id: "overview-1",
          event_type: type,
          content: "private captured data"
        })
    end

    Repo.insert!(%ProjectedSession{
      subject_id: "old-closed",
      host_id: "host",
      session_id: "overview-sess",
      status: "completed",
      processing_version: "1",
      input_revision: "1",
      last_event_at: now,
      gap_count: 2
    })

    seed("completed")

    for {client, requested, outcome} <- [
          {"[internal]", "overview/demo", "success"},
          {"[internal]", "overview/demo", "error"},
          {"public", "overview/demo", "error"},
          {"[internal]", "other/model", "error"}
        ] do
      Repo.insert!(%Backplane.LLM.ProxyRequest{
        operation: "embeddings",
        event_id: Ecto.UUID.generate(),
        requested_model: requested,
        outcome: outcome,
        metadata: %{"client_name" => client}
      })
    end

    {:ok, view, html} = live_with_sandbox(conn, "/memory")
    assert has_element?(view, "#memory-searchable", "3")
    assert has_element?(view, "#memory-collectors", "· 1")
    assert has_element?(view, "#memory-compatible-vectors", "1")
    assert has_element?(view, "#memory-pending-vectors", "· 2")
    assert has_element?(view, "#memory-events-24h", "1")
    assert has_element?(view, "#memory-snapshots-24h", "· 1")
    assert has_element?(view, "#memory-agent-time")
    assert has_element?(view, "#memory-session-gaps", "· 1")
    assert has_element?(view, "#memory-distill-missing[title*='· 1']")
    assert has_element?(view, "#memory-distill-empty")
    assert has_element?(view, "#memory-processing-unavailable")
    assert has_element?(view, "#memory-embedding-requests", "2 total · 1 failed")
    assert has_element?(view, "#memory-text-search", "paused")
    refute has_element?(view, "#memory-record-counts", "fact")
    refute html =~ "private "
    CircuitBreaker.reset()
    view |> element("#memory-health-refresh") |> render_click()
    refute has_element?(view, "#memory-text-search")
  end

  test "snapshots alone do not imply any agent activity", %{conn: conn} do
    {:ok, _} =
      Events.append(%{
        stream_id: "only-host",
        agent_id: "inventory",
        event_type: "host.snapshot.collected"
      })

    {:ok, view, _} = live_with_sandbox(conn, "/memory")
    assert has_element?(view, "#memory-capture-idle")
    assert has_element?(view, "#memory-last-agent", "Never")
    assert has_element?(view, "#memory-events-24h", "0")
    assert has_element?(view, "#memory-snapshots-24h", "· 1")
  end
end
