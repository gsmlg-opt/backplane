defmodule Backplane.Auth.CIMD do
  @moduledoc """
  Resolves OAuth Client ID Metadata Documents from explicitly approved URLs.

  Local policy supplies the allowed resources and scopes. Remote metadata
  supplies the stable identifier, presented app name, redirect URIs, and
  protocol grants. Public clients use no client authentication and S256 PKCE.
  """

  import Ecto.Query

  alias Backplane.Auth.CIMD.{Document, Fetch}
  alias Backplane.Auth.Resources
  alias Backplane.Oauth.Config
  alias Backplane.Oauth.Ecto.{Admin, Client, QueryOptions, Scope}
  alias Backplane.Repo
  alias Backplane.Settings.Setting

  @sources_setting "auth.oauth.cimd_sources"
  @max_sources 100
  @max_scopes_per_source 128
  @parallel_fetches 4
  @fetch_namespace 9_452_701
  @url_namespace 9_452_702

  def enabled? do
    {rules, _version} = sources = sources()
    Enum.any?(Map.keys(rules), &match?({:ok, _, _}, local_policy(&1, sources)))
  end

  def resolve(id) do
    with {:ok, uri, policy} <- local_policy(id),
         {:ok, client} <- resolve_current(id, uri, policy) do
      client
    else
      _unavailable -> nil
    end
  end

  @doc "Verifies operator policy for an existing client without outbound I/O."
  def usable?(%Client{registration_source: "static"}), do: true

  def usable?(%Client{registration_source: "cimd"} = client) do
    with {:ok, _uri, policy} <- local_policy(client.public_identifier) do
      policy.fingerprint == client.metadata_policy
    else
      _invalid -> false
    end
  end

  def usable?(%Client{}), do: false

  defp resolve_current(id, uri, policy) do
    case stored_client(id) do
      %Client{} = client ->
        if current?(client, policy), do: {:ok, client}, else: refresh(id, uri, policy)

      nil ->
        refresh(id, uri, policy)
    end
  end

  defp refresh(id, uri, policy) do
    Repo.transact(fn ->
      with :ok <- acquire_url(id) do
        client = stored_client(id)

        if current?(client, policy) do
          {:ok, client}
        else
          with :ok <- acquire_fetch_slot(),
               {:ok, document, ttl} <- Fetch.get(id, uri, config()),
               {:ok, scopes} <- load_scopes(policy.scopes) do
            persist(client, id, policy, document, scopes, ttl)
          end
        end
      end
    end)
  end

  defp current?(
         %Client{metadata_policy: fingerprint, metadata_expires_at: %DateTime{} = expiry},
         policy
       ) do
    fingerprint == policy.fingerprint and DateTime.after?(expiry, DateTime.utc_now())
  end

  defp current?(_, _), do: false

  defp persist(client, id, policy, document, scopes, ttl) do
    attrs = %{
      name: document.name,
      redirect_uris: document.redirect_uris,
      supported_grant_types: document.grants ++ ["revoke"],
      authorized_scopes: Enum.map(scopes, &%{id: &1.id}),
      metadata_expires_at: DateTime.add(DateTime.utc_now(), ttl, :second),
      metadata_policy: policy.fingerprint
    }

    case client do
      nil -> create(id, attrs, policy)
      %Client{} -> update_client(client, attrs, policy)
    end
    |> case do
      {:ok, row} -> {:ok, Repo.preload(row, :authorized_scopes)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp create(id, attrs, policy) do
    Admin.create_client(
      Map.merge(attrs, %{
        public_identifier: id,
        registration_source: "cimd",
        confidential: false,
        pkce: true,
        public_refresh_token: true,
        public_revoke: true,
        authorize_scope: true,
        token_endpoint_auth_methods: ["none"],
        access_token_ttl: min(600, Config.access_token_max_ttl()),
        authorization_code_ttl: min(60, Config.authorization_code_max_ttl()),
        refresh_token_ttl: min(2_592_000, Config.refresh_token_max_ttl()),
        id_token_ttl: min(600, Config.id_token_max_ttl()),
        metadata: %{"backplane_resources" => policy.resources}
      })
    )
  end

  defp update_client(client, attrs, policy) do
    revision =
      if client.redirect_uris == attrs.redirect_uris and
           client.supported_grant_types == attrs.supported_grant_types and
           client.name == attrs.name and client.metadata_policy == policy.fingerprint do
        client.metadata_revision
      else
        client.metadata_revision + 1
      end

    metadata = Map.put(client.metadata || %{}, "backplane_resources", policy.resources)

    client
    |> Client.update_changeset(Map.put(attrs, :metadata, metadata))
    |> Ecto.Changeset.change(Map.take(attrs, [:metadata_expires_at, :metadata_policy]))
    |> Ecto.Changeset.put_change(:metadata_revision, revision)
    |> Repo.update(QueryOptions.credentials())
  end

  defp load_scopes(names) do
    scopes = Scope |> where([scope], scope.name in ^names) |> Repo.all()
    if length(scopes) == length(names), do: {:ok, scopes}, else: {:error, :unknown_scope}
  end

  defp stored_client(id) do
    Client
    |> where(registration_source: "cimd", public_identifier: ^id)
    |> preload(:authorized_scopes)
    |> Repo.one(QueryOptions.credentials())
  end

  defp local_policy(id, {rules, version} \\ sources()) do
    with {:ok, uri} <- Document.client_uri(id),
         {:ok, resources, scopes} <- source_fields(Map.get(rules, id), version),
         true <- is_list(scopes) and Enum.all?(scopes, &is_binary/1),
         true <- is_list(resources),
         {:ok, keys} <- Resources.normalize_keys(resources),
         :ok <- validate_scopes(scopes, keys, version),
         :ok <- Resources.validate_origin(keys),
         false <-
           id == Config.issuer() or
             Enum.any?(keys ++ Resources.keys(), &(Resources.uri(&1) == id)) do
      scopes = scopes |> Enum.uniq() |> Enum.sort()
      resources = keys |> Enum.map(&Resources.to_persisted/1) |> Enum.sort()
      fingerprint = fingerprint(resources, scopes, version)
      {:ok, uri, %{resources: resources, scopes: scopes, fingerprint: Base.encode16(fingerprint)}}
    else
      _disallowed -> {:error, :unapproved_client}
    end
  end

  defp source_fields(%{resources: resources, scopes: scopes}, :boot), do: {:ok, resources, scopes}

  defp source_fields(%{"resources" => resources, "scopes" => scopes} = rule, {:runtime, _})
       when map_size(rule) == 2 and is_list(resources) and is_list(scopes) do
    if Enum.all?(resources, &is_binary/1), do: {:ok, resources, scopes}, else: :error
  end

  defp source_fields(_, _), do: :error

  defp validate_scopes(_scopes, _resources, :boot), do: :ok

  defp validate_scopes(scopes, resources, {:runtime, _version}) do
    if length(scopes) <= @max_scopes_per_source and
         Enum.all?(scopes, &allowed_scope?(&1, resources)),
       do: :ok,
       else: :error
  end

  defp allowed_scope?(scope, _resources) when scope in ["openid", "profile", "email"], do: true

  defp allowed_scope?(scope, resources),
    do: Enum.any?(resources, &Resources.valid_scope?(&1, scope))

  defp fingerprint(resources, scopes, version) do
    data =
      case version do
        :boot -> {resources, scopes}
        {:runtime, updated_at} -> {:runtime, updated_at, resources, scopes}
      end

    :crypto.hash(:sha256, :erlang.term_to_binary(data))
  end

  defp sources do
    selected =
      case Keyword.fetch(config(), :sources) do
        {:ok, rules} -> {rules, :boot}
        :error -> runtime_sources()
      end

    case selected do
      {rules, version} when is_map(rules) and map_size(rules) <= @max_sources -> {rules, version}
      _invalid -> {%{}, :disabled}
    end
  end

  defp runtime_sources do
    opts = [timeout: 2_000] ++ QueryOptions.credentials()

    case Repo.get(Setting, @sources_setting, opts) do
      %Setting{value_type: "json", value: %{"v" => rules}, updated_at: updated_at} ->
        {rules, {:runtime, updated_at}}

      _invalid ->
        :disabled
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error, RuntimeError] -> :disabled
  end

  defp config, do: Application.get_env(:backplane_auth, __MODULE__, [])

  defp acquire_url(id) do
    if try_lock(@url_namespace, :erlang.phash2(id)), do: :ok, else: {:error, :metadata_busy}
  end

  defp acquire_fetch_slot do
    if Enum.any?(1..@parallel_fetches, &try_lock(@fetch_namespace, &1)),
      do: :ok,
      else: {:error, :metadata_busy}
  end

  defp try_lock(namespace, id) do
    case Repo.query("SELECT pg_try_advisory_xact_lock($1, $2)", [namespace, id]) do
      {:ok, %{rows: [[true]]}} -> true
      _unavailable -> false
    end
  end
end
