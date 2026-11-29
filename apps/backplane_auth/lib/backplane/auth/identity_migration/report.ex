defmodule Backplane.Auth.IdentityMigration.Report do
  @moduledoc false

  alias Backplane.Oauth.Config
  alias Backplane.Repo

  @supported_auth_methods ~w(none client_secret_basic client_secret_post)
  @rollout_ttls %{
    "authorization_code_ttl" => 60,
    "access_token_ttl" => 600,
    "refresh_token_ttl" => 2_592_000,
    "id_token_ttl" => 3_600
  }

  def scan(completed?) do
    users =
      rows!(
        "SELECT id::text, email, name, active, last_login_at, inserted_at, updated_at FROM users ORDER BY id"
      )
      |> normalize_emails()

    canonical = rows!("SELECT id::text, email FROM auth_users ORDER BY id") |> normalize_emails()
    canonical_ids = MapSet.new(canonical, & &1["id"])
    legacy_ids = MapSet.new(users, & &1["id"])
    legacy = legacy_identities()
    {identities, identity_conflicts} = identity_mappings(legacy, legacy_ids)
    subjects = oauth_subjects(canonical_ids, legacy_ids, completed?)

    conflicts =
      if completed? do
        []
      else
        email_conflicts(users, canonical) ++
          uuid_conflicts(users, canonical_ids) ++
          identity_conflicts ++
          identity_collisions(identities) ++
          subject_conflicts(subjects)
      end

    report = %{
      cutover_complete: completed?,
      counts: %{
        canonical_users: length(canonical),
        legacy_users: length(users),
        legacy_identities: length(legacy),
        providers: count!("auth_providers"),
        canonical_identities: optional_count!("auth_identities"),
        mapped_legacy_users: optional_count!("auth_identity_mappings")
      },
      conflicts: conflicts,
      oauth_subjects: subjects,
      oauth_clients: oauth_clients(),
      named_resources: named_resources(),
      resource_policy: resource_policy(),
      legacy_sessions: legacy_session_count(),
      legacy_users_without_enabled_identity: unavailable_users(users, identities, legacy)
    }

    {report, Enum.map(users, &canonical_user/1), identities}
  end

  defp normalize_emails(users) do
    Enum.map(
      users,
      &Map.update!(&1, "email", fn email -> email |> String.trim() |> String.downcase() end)
    )
  end

  defp canonical_user(user) do
    %{
      id: user["id"],
      email: user["email"],
      name: user["name"],
      active: user["active"],
      last_login_at: utc(user["last_login_at"]),
      inserted_at: utc(user["inserted_at"]),
      updated_at: utc(user["updated_at"])
    }
  end

  defp legacy_identities do
    rows!("""
    SELECT i.id::text, i.user_id::text, i.provider_id::text, i.subject, i.email, i.name,
      i.raw_claims->>'iss' AS claim_issuer, i.raw_claims->>'sub' AS claim_subject,
      i.raw_claims->>'id' AS claim_github_id,
      i.last_login_at, i.inserted_at, i.updated_at, p.kind, p.issuer,
      p.userinfo_url, p.enabled AS provider_enabled
    FROM user_identities i LEFT JOIN auth_providers p ON p.id = i.provider_id
    ORDER BY i.id
    """)
  end

  defp identity_mappings(legacy, legacy_ids) do
    lists =
      Enum.map(legacy, fn identity ->
        with true <- MapSet.member?(legacy_ids, identity["user_id"]),
             true <- is_binary(identity["kind"]),
             {:ok, issuer, source} <- issuer_evidence(identity) do
          %{
            id: identity["id"],
            user_id: identity["user_id"],
            provider_id: identity["provider_id"],
            subject: identity["subject"],
            email: identity["email"],
            name: identity["name"],
            issuer: issuer,
            verification_source: source,
            seen_at: utc(identity["last_login_at"]),
            inserted_at: utc(identity["inserted_at"]),
            updated_at: utc(identity["updated_at"])
          }
        else
          false ->
            %{kind: :missing_identity_reference, identity_id: identity["id"]}

          :error ->
            %{
              kind: :unconfirmed_identity_issuer,
              identity_id: identity["id"],
              provider_id: identity["provider_id"]
            }
        end
      end)

    Enum.split_with(lists, &Map.has_key?(&1, :issuer))
  end

  defp issuer_evidence(%{
         "kind" => "oidc",
         "issuer" => issuer,
         "claim_issuer" => issuer,
         "subject" => subject,
         "claim_subject" => subject
       })
       when is_binary(issuer) and is_binary(subject) and byte_size(subject) > 0 do
    case URI.new(issuer) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil}}
      when is_binary(host) and host != "" ->
        {:ok, issuer, "legacy_oidc_issuer_subject"}

      _ ->
        :error
    end
  end

  defp issuer_evidence(%{
         "kind" => "oauth2",
         "userinfo_url" => "https://api.github.com/user",
         "subject" => subject,
         "claim_github_id" => subject
       })
       when is_binary(subject) do
    if Regex.match?(~r/\A[1-9][0-9]*\z/, subject),
      do: {:ok, "https://github.com", "legacy_github_subject"},
      else: :error
  end

  defp issuer_evidence(_identity), do: :error

  defp email_conflicts(users, canonical) do
    all =
      Enum.map(users, &Map.put(&1, "table", "users")) ++
        Enum.map(canonical, &Map.put(&1, "table", "auth_users"))

    duplicates =
      all
      |> Enum.group_by(& &1["email"])
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(fn
        {_email, [_unique]} ->
          []

        {_email, group} ->
          [%{kind: :normalized_email_collision, users: Enum.map(group, &user_reference/1)}]
      end)

    invalid =
      for user <- all, not Regex.match?(~r/\A[^@\s]+@[^@\s]+\z/, user["email"]) do
        %{kind: :invalid_email, user: user_reference(user)}
      end

    duplicates ++ invalid
  end

  defp user_reference(user), do: Map.take(user, ["id", "table"])

  defp uuid_conflicts(users, canonical_ids) do
    for %{"id" => id} <- users, MapSet.member?(canonical_ids, id) do
      %{kind: :uuid_collision, user_id: id}
    end
  end

  defp identity_collisions(identities) do
    existing =
      if present_table?("auth_identities") do
        rows!("SELECT id::text, issuer, subject FROM auth_identities")
        |> Enum.map(&%{id: &1["id"], issuer: &1["issuer"], subject: &1["subject"]})
      else
        []
      end

    (identities ++ existing)
    |> Enum.group_by(&{&1.issuer, &1.subject}, & &1.id)
    |> Enum.flat_map(fn
      {_subject, [_unique]} -> []
      {_subject, ids} -> [%{kind: :issuer_subject_collision, identity_ids: Enum.sort(ids)}]
    end)
    |> Enum.sort_by(& &1.identity_ids)
  end

  defp oauth_subjects(canonical_ids, legacy_ids, completed?) do
    rows!("""
    SELECT t.client_id::text, t.sub, count(*) AS historical_credentials,
      count(*) FILTER (WHERE t.revoked_at IS NULL AND
        t.expires_at > extract(epoch FROM now())) AS active_code_or_access,
      count(*) FILTER (WHERE t.refresh_token IS NOT NULL AND t.refresh_token_revoked_at IS NULL
        AND t.inserted_at + c.refresh_token_ttl * interval '1 second' > timezone('UTC', now())) AS active_refresh
    FROM oauth_tokens t LEFT JOIN oauth_clients c ON c.id = t.client_id
    WHERE t.sub IS NOT NULL
    GROUP BY t.client_id, t.sub ORDER BY t.client_id, t.sub
    """)
    |> Enum.map(fn %{"sub" => sub} = usage ->
      source =
        case {MapSet.member?(canonical_ids, sub), MapSet.member?(legacy_ids, sub)} do
          {true, true} when completed? -> :mapped_legacy_user
          {true, true} -> :shared_uuid
          {true, false} -> :canonical_user
          {false, true} -> :legacy_user
          {false, false} -> :missing_user
        end

      usage
      |> Map.delete("sub")
      |> Map.merge(%{
        source: source,
        subject_id: uuid_or_nil(sub),
        subject_after_import:
          if(source in [:canonical_user, :legacy_user, :mapped_legacy_user], do: uuid_or_nil(sub))
      })
    end)
  end

  defp subject_conflicts(subjects) do
    for subject <- subjects,
        subject.source == :missing_user,
        subject["active_code_or_access"] > 0 or subject["active_refresh"] > 0 do
      %{
        kind: :unresolved_oauth_subject,
        client_id: subject["client_id"],
        subject_id: subject.subject_id
      }
    end
  end

  defp oauth_clients do
    configured_limits = %{
      "authorization_code_ttl" => Config.authorization_code_max_ttl(),
      "access_token_ttl" => Config.access_token_max_ttl(),
      "refresh_token_ttl" => Config.refresh_token_max_ttl(),
      "id_token_ttl" => Config.id_token_max_ttl()
    }

    rows!("""
    SELECT id::text, confidential, pkce, supported_grant_types, token_endpoint_auth_methods,
      authorization_code_ttl, access_token_ttl, refresh_token_ttl, id_token_ttl,
      COALESCE(metadata->'disabled' = 'true'::jsonb, false) AS disabled,
      COALESCE(metadata->'backplane_resources', '[]'::jsonb) AS resources
    FROM oauth_clients ORDER BY id
    """)
    |> Enum.map(fn client ->
      resources = Enum.filter(List.wrap(client["resources"]), &(&1 in ~w(mcp v1 skill_protocol)))

      auth_methods =
        Enum.filter(client["token_endpoint_auth_methods"], &(&1 in @supported_auth_methods))

      unsupported =
        length(auth_methods) != length(client["token_endpoint_auth_methods"])

      client
      |> Map.drop(["resources", "supported_grant_types", "token_endpoint_auth_methods"])
      |> Map.merge(%{
        resources: resources,
        supported_auth_methods: auth_methods,
        unsupported_auth_method: unsupported,
        requires_s256_upgrade:
          not client["pkce"] and "authorization_code" in client["supported_grant_types"],
        exceeds_rollout_ttl_targets: exceeding_ttls(client, @rollout_ttls),
        exceeds_configured_ttl_limits: exceeding_ttls(client, configured_limits)
      })
    end)
  end

  defp exceeding_ttls(client, limits) do
    for {field, limit} <- limits, is_integer(limit) and client[field] > limit, into: %{} do
      {field, %{configured: client[field], threshold: limit}}
    end
  end

  defp named_resources do
    rows!("""
    SELECT name, enabled, mcp_enabled, llm_enabled, restrict_clients FROM endpoints ORDER BY name
    """)
  end

  defp resource_policy do
    mode = Application.get_env(:backplane_auth, :resource_auth_mode, :required)

    enabled =
      case Repo.query!(
             "SELECT value->'v' = 'true'::jsonb FROM system_settings WHERE key = $1",
             [Backplane.Clients.auth_bypass_key()],
             log: false
           ).rows do
        [[true]] -> true
        _ -> false
      end

    %{
      mode: mode,
      legacy_bypass_enabled: enabled,
      bypass_ignored: enabled and mode != :development,
      machine_clients: count!("clients")
    }
  end

  defp unavailable_users(users, identities, legacy) do
    enabled = MapSet.new(Enum.filter(legacy, & &1["provider_enabled"]), & &1["id"])
    reachable = MapSet.new(Enum.filter(identities, &MapSet.member?(enabled, &1.id)), & &1.user_id)

    for user <- users,
        user["active"] and not MapSet.member?(reachable, user["id"]),
        do: user["id"]
  end

  defp legacy_session_count do
    condition =
      if present_table?("auth_identity_cutovers"), do: "AND authenticated_at IS NULL", else: ""

    [%{"count" => total}] =
      rows!("""
      SELECT count(*) FROM auth_sessions
      WHERE revoked_at IS NULL AND expires_at > timezone('UTC', now()) #{condition}
      """)

    total
  end

  defp optional_count!(table), do: if(present_table?(table), do: count!(table), else: 0)

  defp present_table?(table) do
    %{rows: [[present]]} = Repo.query!("SELECT to_regclass($1) IS NOT NULL", [table], log: false)
    present
  end

  defp count!(table) do
    [%{"count" => total}] = rows!("SELECT count(*) FROM " <> table)
    total
  end

  defp rows!(sql) do
    %{columns: columns, rows: rows} = Repo.query!(sql, [], log: false, timeout: :infinity)
    Enum.map(rows, &Map.new(Enum.zip(columns, &1)))
  end

  defp uuid_or_nil(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp utc(nil), do: nil
  defp utc(%NaiveDateTime{} = time), do: DateTime.from_naive!(time, "Etc/UTC")
end
