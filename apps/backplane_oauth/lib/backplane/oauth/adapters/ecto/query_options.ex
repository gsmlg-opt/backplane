defmodule Backplane.Oauth.Ecto.QueryOptions do
  @moduledoc false

  # Ecto SQL telemetry receives both bound parameters and returned rows.
  # Suppress both sinks on statements carrying plaintext OAuth credentials.
  def credentials, do: [log: false, telemetry_event: nil]
end
