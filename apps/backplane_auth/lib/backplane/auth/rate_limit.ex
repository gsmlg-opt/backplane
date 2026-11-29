defmodule Backplane.Auth.RateLimit do
  @moduledoc "Fixed five-minute windows backed by PostgreSQL on all gateway nodes."
  alias Backplane.Repo

  def login(email, ip) do
    with :ok <- take("source", to_string(ip), 100),
         do: take("account", String.downcase(String.trim(email)), 20)
  end

  def take(kind, key, limit) do
    digest = :crypto.hash(:sha256, [kind, 0, key])
    window = div(System.system_time(:second), 300)

    sql = """
    INSERT INTO auth_rate_windows (bucket, starts_at, requests) VALUES ($1,$2,1)
    ON CONFLICT (bucket, starts_at) DO UPDATE SET requests = auth_rate_windows.requests + 1
      WHERE auth_rate_windows.requests < $3 RETURNING requests
    """

    case Repo.query!(sql, [digest, window, limit], log: false).num_rows do
      1 -> :ok
      0 -> {:error, :rate_limited}
    end
  end

  def cleanup,
    do:
      Repo.query!("DELETE FROM auth_rate_windows WHERE starts_at < $1", [
        div(System.system_time(:second), 300)
      ])
end
