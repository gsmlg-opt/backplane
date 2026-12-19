defmodule Backplane.PubSubBroadcaster do
  @moduledoc """
  Centralized PubSub topic definitions and broadcast helpers.

  Topics (per PRD Section 11.6):
  - `upstream:<prefix>` — upstream state changes
  - `skills:sync` — skill sync lifecycle
  - `tools:call` — tool call events
  - `config:reloaded` — configuration reload events
  """

  @pubsub Backplane.PubSub

  # Topic builders

  def upstream_topic(prefix), do: "upstream:#{prefix}"
  def marketplaces_topic, do: "plugins:marketplaces"
  def skills_sync_topic, do: "skills:sync"
  def mcp_notifications_topic, do: "mcp:notifications"
  def tools_call_topic, do: "tools:call"
  def config_reloaded_topic, do: "config:reloaded"

  # Subscriptions

  def subscribe(topic) do
    Phoenix.PubSub.subscribe(@pubsub, topic)
  end

  # Broadcasts

  def broadcast_upstream(prefix, event, payload \\ %{}) do
    Phoenix.PubSub.broadcast(
      @pubsub,
      upstream_topic(prefix),
      {event, Map.put(payload, :prefix, prefix)}
    )
  end

  def broadcast_marketplaces_changed(slugs) do
    Phoenix.PubSub.broadcast(@pubsub, marketplaces_topic(), {:marketplaces_changed, slugs})
  end

  def broadcast_skills_sync(event, payload \\ %{}) do
    Phoenix.PubSub.broadcast(@pubsub, skills_sync_topic(), {event, payload})
  end

  def broadcast_mcp_notification(method) do
    Phoenix.PubSub.broadcast(
      @pubsub,
      mcp_notifications_topic(),
      {:mcp_notification, %{jsonrpc: "2.0", method: method}}
    )
  end

  def broadcast_prompts_list_changed do
    broadcast_mcp_notification("notifications/prompts/list_changed")
  end

  def broadcast_resources_list_changed do
    broadcast_mcp_notification("notifications/resources/list_changed")
  end

  def broadcast_tools_call(event, payload \\ %{}) do
    Phoenix.PubSub.broadcast(@pubsub, tools_call_topic(), {event, payload})
  end

  def broadcast_config_reloaded(payload \\ %{}) do
    Phoenix.PubSub.broadcast(@pubsub, config_reloaded_topic(), {:reloaded, payload})
  end

  def llm_providers_topic, do: "llm:providers"

  def broadcast_llm_providers(event, payload \\ %{}) do
    Phoenix.PubSub.broadcast(@pubsub, llm_providers_topic(), {event, payload})
  end

  # Credentials

  def credentials_topic, do: "credentials:changed"

  def broadcast_credential_changed(name) when is_binary(name) do
    Phoenix.PubSub.broadcast(@pubsub, credentials_topic(), {:credential_changed, name})
  end

  def broadcast_credentials_reloaded do
    Phoenix.PubSub.broadcast(@pubsub, credentials_topic(), :credentials_reloaded)
  end
end
