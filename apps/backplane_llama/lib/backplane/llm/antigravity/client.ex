defmodule Backplane.LLM.Antigravity.Client do
  @moduledoc false

  @cli "antigravity/cli/1.6.1 (aidev_client; os_type=linux; arch=amd64)"
  @google_endpoints ~w(https://cloudcode-pa.googleapis.com https://daily-cloudcode-pa.googleapis.com)
  @desktop ~r{\Aantigravity/\d+\.\d+\.\d+ (?:darwin|linux|win32)/(?:x64|arm64)\z}

  def default_user_agent, do: @cli

  # Cloud Code returns a successful but reduced catalog for legacy desktop
  # identities. Use the same client for discovery and subsequent model calls.
  def user_agent(%{base_url: url, backend_config: %{"user_agent" => ua}}) when is_binary(ua) do
    if url in @google_endpoints and Regex.match?(@desktop, ua), do: @cli, else: ua
  end

  def user_agent(_api), do: @cli
end
