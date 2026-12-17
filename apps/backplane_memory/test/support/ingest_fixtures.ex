defmodule Backplane.Memory.IngestFixtures do
  alias Backplane.Memory.Ingest.EventValidator

  def ingest_auth_context(host_id, overrides \\ %{}) do
    Map.merge(
      %{
        host_id: host_id,
        auth_token_id: "token-#{host_id}",
        scopes: ["host_agent.capture"]
      },
      overrides
    )
  end

  def valid_event(overrides \\ %{}) do
    payload = Map.get(overrides, "payload", %{"message" => "hello"})

    Map.merge(
      %{
        "event_id" => Ecto.UUID.generate(),
        "schema_version" => 1,
        "host_id" => "host-1",
        "agent_id" => "agent-1",
        "client_id" => "codex-cli",
        "integration" => "codex",
        "project" => "/workspace/backplane",
        "scope" => "project:backplane",
        "session_id" => "session-1",
        "parent_session_id" => nil,
        "sequence" => 1,
        "event_type" => "agent.prompt.submitted",
        "occurred_at" => "2026-08-04T01:00:00.000Z",
        "captured_at" => "2026-08-04T01:00:00.010Z",
        "idempotency_key" => "codex:session-1:1",
        "payload_hash" => EventValidator.payload_hash(payload),
        "privacy" => %{"filtered" => true, "filter_version" => "1"},
        "trace" => %{"correlation_id" => "correlation-1"},
        "payload" => payload
      },
      overrides
    )
  end

  def lifecycle_events(integration, session, hooks) do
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
end
