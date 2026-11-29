defmodule Backplane.Auth.IdentityMigrationTest do
  use Backplane.Auth.DataCase, async: false

  alias Backplane.Accounts, as: Legacy
  alias Backplane.Auth.{Accounts, Identities, IdentityMigration, OAuth, ResourceOwners}
  alias Backplane.Auth.Schemas.Session
  alias Backplane.Oauth.Ecto.Token
  alias Backplane.Oauth.ResourceOwner

  @issuer "https://accounts.google.com"

  test "preflight reports collisions without disclosing contact details or raw claims" do
    {:ok, %{user: legacy}} = legacy_user("shared@example.test", "subject")
    {:ok, _canonical} = Accounts.create_user(%{email: "shared@example.test"})
    {:ok, %{identity: unresolved}} = legacy_user("unconfirmed@example.test", "other", nil)

    report = IdentityMigration.preflight()
    assert report.counts.legacy_users == 2
    assert report.counts.canonical_users == 1
    assert Enum.any?(report.conflicts, &(&1.kind == :normalized_email_collision))

    assert Enum.any?(report.conflicts, fn conflict ->
             conflict.kind == :unconfirmed_identity_issuer and
               conflict.identity_id == unresolved.id
           end)

    serialized = Formata.JSON.encode!(report)
    refute serialized =~ "shared@example.test"
    refute serialized =~ "unconfirmed@example.test"
    refute serialized =~ "nonpublic-raw-claim"
    assert {:error, %{conflicts: [_ | _]}} = IdentityMigration.cutover()
    refute IdentityMigration.ready?()
    assert Accounts.get_user(legacy.id) == nil
  end

  test "cutover preserves UUID subjects, revokes legacy evidence, and freezes legacy writes" do
    {:ok, %{user: legacy, identity: legacy_identity}} =
      legacy_user("legacy@example.test", "subject")

    {:ok, canonical} = Accounts.create_user(%{email: "canonical@example.test"})
    {:ok, client} = OAuth.create_client(%{public: true, name: "Legacy test client"})

    now = DateTime.utc_now()

    legacy_session =
      Repo.insert!(%Session{
        user_id: canonical.id,
        token_hash: "old_browser_session_digest",
        expires_at: DateTime.add(now, 3600)
      })

    old_token =
      Repo.insert!(%Token{
        type: "access_token",
        sub: legacy.id,
        client_id: client.id,
        value: "synthetic_legacy_access_token",
        refresh_token: "synthetic_legacy_refresh_token",
        expires_at: DateTime.to_unix(now) + 3600
      })

    machine_token =
      Repo.insert!(%Token{
        type: "access_token",
        sub: nil,
        client_id: client.id,
        value: "synthetic_machine_token",
        expires_at: DateTime.to_unix(now) + 3600
      })

    assert %{conflicts: [], oauth_subjects: [%{source: :legacy_user, subject_after_import: id}]} =
             IdentityMigration.preflight()

    assert id == legacy.id

    assert {:ok,
            %{
              status: :complete,
              imported_users: 1,
              imported_identities: 1,
              revoked_oauth_rows: 1,
              revoked_sessions: 1
            }} = IdentityMigration.cutover()

    assert IdentityMigration.ready?()
    assert {:ok, %{status: :already_complete}} = IdentityMigration.cutover()
    assert IdentityMigration.preflight().counts.mapped_legacy_users == 1

    assert %{id: ^id, email_verified_at: nil} = Accounts.get_user(id)
    assert {:ok, %ResourceOwner{sub: ^id}} = ResourceOwners.get_by(sub: id)
    assert {:ok, %ResourceOwner{sub: canonical_sub}} = ResourceOwners.get_by(sub: canonical.id)
    assert canonical_sub == canonical.id
    migrated_identity = Identities.get_by_subject(@issuer, "subject")
    assert migrated_identity.user_id == id
    assert migrated_identity.id == legacy_identity.id
    assert migrated_identity.verification_source == "legacy_oidc_issuer_subject"

    assert Repo.get!(Session, legacy_session.id).revoked_at
    assert Repo.get!(Token, old_token.id).revoked_at
    assert Repo.get!(Token, old_token.id).refresh_token_revoked_at
    refute Repo.get!(Token, machine_token.id).revoked_at

    assert {:error, :canonical_identity_cutover} =
             Legacy.provision_federated_user(migrated_identity.provider, %{
               "sub" => "another",
               "email" => "another@example.test"
             })

    assert {:error, %Postgrex.Error{postgres: %{code: :read_only_sql_transaction}}} =
             Repo.query("UPDATE users SET active = false", [], mode: :savepoint, log: false)
  end

  defp legacy_user(email, subject, issuer \\ @issuer) do
    slug = String.replace(subject, "_", "-")

    {:ok, provider} =
      Legacy.create_auth_provider(%{
        slug: slug,
        name: "Google",
        kind: "oidc",
        issuer: @issuer,
        client_id: "sample",
        client_secret: "synthetic-provider-secret"
      })

    Legacy.provision_federated_user(provider, %{
      "iss" => issuer,
      "sub" => subject,
      "email" => email,
      "email_verified" => true,
      "unused" => "nonpublic-raw-claim"
    })
  end
end
