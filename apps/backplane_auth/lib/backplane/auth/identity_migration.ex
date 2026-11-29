defmodule Backplane.Auth.IdentityMigration do
  @moduledoc "Read-only identity preflight and one-time canonical cutover."

  alias Backplane.Auth.IdentityMigration.Report
  alias Backplane.Auth.Schemas.{Identity, User}
  alias Backplane.Repo

  def ready? do
    expanded?() and
      scalar!("SELECT completed_at IS NOT NULL FROM auth_identity_cutovers WHERE id = 1")
  end

  def preflight, do: Report.scan(ready?()) |> elem(0)

  @doc """
  Imports one-to-one legacy accounts and identities, freezes the old tables, and revokes
  pre-cutover human credentials in one transaction. Run with every gateway node stopped.
  """
  def cutover do
    if expanded?() do
      Repo.transact(
        fn ->
          query!("""
          LOCK TABLE users, user_identities, auth_providers, auth_users, auth_identities,
            auth_identity_mappings, auth_sessions, oauth_tokens, oauth_clients
            IN SHARE ROW EXCLUSIVE MODE
          """)

          if ready?() do
            {:ok, %{status: :already_complete}}
          else
            {report, users, identities} = Report.scan(false)

            case report.conflicts do
              [] -> finish_cutover(users, identities)
              _ -> {:error, report}
            end
          end
        end,
        timeout: :infinity
      )
    else
      {:error, :identity_schema_not_expanded}
    end
  end

  defp finish_cutover(users, identities) do
    insert_batches(User, users)

    query!("""
    INSERT INTO auth_identity_mappings (legacy_user_id, user_id, source, version, migrated_at)
    SELECT id, id, 'legacy_users_uuid', 1, timezone('UTC', now()) FROM users
    """)

    insert_batches(Identity, identities)

    revoked_sessions =
      query!("""
      UPDATE auth_sessions SET revoked_at = timezone('UTC', now()), updated_at = timezone('UTC', now())
      WHERE revoked_at IS NULL AND authenticated_at IS NULL
      """).num_rows

    revoked_oauth_rows =
      query!("""
      UPDATE oauth_tokens SET
        revoked_at = COALESCE(revoked_at, timezone('UTC', now())),
        refresh_token_revoked_at = CASE WHEN refresh_token IS NOT NULL
          THEN COALESCE(refresh_token_revoked_at, timezone('UTC', now())) ELSE refresh_token_revoked_at END
      WHERE sub IS NOT NULL AND
        (revoked_at IS NULL OR (refresh_token IS NOT NULL AND refresh_token_revoked_at IS NULL))
      """).num_rows

    query!("UPDATE auth_identity_cutovers SET completed_at = timezone('UTC', now()) WHERE id = 1")

    {:ok,
     %{
       status: :complete,
       imported_users: length(users),
       imported_identities: length(identities),
       revoked_sessions: revoked_sessions,
       revoked_oauth_rows: revoked_oauth_rows
     }}
  end

  defp insert_batches(schema, rows) do
    for batch <- Enum.chunk_every(rows, 1_000), do: Repo.insert_all(schema, batch, log: false)
  end

  defp expanded?, do: scalar!("SELECT to_regclass('auth_identity_cutovers') IS NOT NULL")

  defp scalar!(sql) do
    %{rows: [[value]]} = query!(sql)
    value
  end

  defp query!(sql), do: Repo.query!(sql, [], log: false, timeout: :infinity)
end
