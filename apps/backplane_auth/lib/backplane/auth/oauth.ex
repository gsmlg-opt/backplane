defmodule Backplane.Auth.OAuth do
  @moduledoc "OAuth client and scope management for Backplane Auth."

  import Ecto.Changeset
  import Ecto.Query

  alias Backplane.Auth.Resources
  alias Backplane.Endpoints
  alias Backplane.Repo
  alias Backplane.Oauth.Ecto.Admin
  alias Backplane.Oauth.Ecto.{Client, QueryOptions, Scope}
  alias Backplane.Oauth.Ecto.Clients, as: ProtocolClients

  @supported_grant_types ["authorization_code", "refresh_token", "revoke", "introspect"]
  @secret_auth_methods ["client_secret_basic", "client_secret_post"]

  def create_scope(attrs) when is_map(attrs) do
    attrs
    |> normalize_scope_attrs()
    |> Admin.create_scope()
  end

  def get_scope(name) when is_binary(name) do
    Repo.get_by(Scope, name: String.trim(name))
  end

  def list_scopes do
    Scope
    |> order_by(:name)
    |> Repo.all()
  end

  def create_client(attrs) when is_map(attrs) do
    Repo.transact(fn ->
      with {:ok, attrs} <- normalize_client_attrs(attrs),
           :ok <- validate_client_attrs(attrs),
           {:ok, scopes} <- ensure_scopes(attrs.scopes),
           {:ok, client} <- Admin.create_client(to_boruta_client_attrs(attrs, scopes)) do
        client = Repo.preload(client, :authorized_scopes)

        if client.confidential do
          {:ok, %{client: client, secret: client.secret}}
        else
          {:ok, client}
        end
      end
    end)
    |> normalize_configured_client_error(attrs)
  end

  def update_client(%Client{} = client, attrs) when is_map(attrs) do
    with_locked_client(client, fn current ->
      with {:ok, changes} <- editable_client_attrs(current, atomize_keys(attrs)),
           :ok <- validate_client_name(changes.name),
           :ok <- validate_client_redirects(changes.redirect_uris),
           {:ok, scopes} <- ensure_scopes(changes.scopes) do
        attrs =
          changes
          |> Map.take([:name, :redirect_uris, :secret, :metadata])
          |> Map.put(:authorized_scopes, scope_attrs(scopes))

        Admin.update_client(current, attrs)
      end
    end)
  end

  def rotate_client_secret(%Client{} = client) do
    with {:ok, client} <- Admin.regenerate_client_secret(client) do
      {:ok, %{client: Repo.preload(client, :authorized_scopes), secret: client.secret}}
    end
  end

  def disable_client(%Client{} = client) do
    with_locked_client(client, fn current ->
      update_client_metadata(current, Map.put(current.metadata || %{}, "disabled", true))
    end)
  end

  def client_disabled?(%Client{metadata: metadata}) when is_map(metadata) do
    Map.get(metadata, "disabled") == true or Map.get(metadata, :disabled) == true
  end

  def client_disabled?(%Client{}), do: false

  def client_enabled?(%Client{} = client),
    do: not client_disabled?(client) and Backplane.Auth.CIMD.usable?(client)

  @spec client_resources(Client.t()) :: list(Resources.key())
  def client_resources(%Client{metadata: metadata}) do
    values =
      case metadata || %{} do
        %{"backplane_resources" => values} when is_list(values) -> values
        %{backplane_resources: values} when is_list(values) -> values
        _metadata -> []
      end

    case Resources.normalize_keys(values) do
      {:ok, resources} -> resources
      {:error, :invalid_resource} -> []
    end
  end

  @spec client_allows_resource?(Client.t(), Resources.key()) :: boolean()
  def client_allows_resource?(%Client{} = client, {:endpoint, name, base}) do
    feature = if base == :mcp, do: :mcp, else: :llm

    base in client_resources(client) and
      case Endpoints.active(name, feature) do
        {:ok, endpoint} -> Endpoints.client_allowed?(endpoint, :oauth, client.id)
        :error -> false
      end
  end

  def client_allows_resource?(%Client{} = client, resource),
    do: resource in client_resources(client)

  @spec enabled_client_for_resource?(Resources.key()) :: boolean()
  def enabled_client_for_resource?({:endpoint, _name, _base}), do: true

  def enabled_client_for_resource?(resource) do
    Enum.any?(list_clients(), fn client ->
      client_enabled?(client) and client_allows_resource?(client, resource)
    end)
  end

  @spec update_client_resources(Client.t(), list(Resources.key() | String.t())) ::
          {:ok, Client.t()}
          | {:error, :invalid_resource | :https_required | :not_found | Ecto.Changeset.t()}
  def update_client_resources(%Client{} = client, values) do
    with {:ok, resources} <- normalize_resource_keys(values),
         :ok <- Resources.validate_origin(resources) do
      with_locked_client(client, fn current ->
        metadata =
          Map.put(
            current.metadata || %{},
            "backplane_resources",
            Enum.map(resources, &to_string/1)
          )

        update_client_metadata(current, metadata)
      end)
    end
  end

  def get_enabled_client(id) when is_binary(id) do
    case get_client(id) do
      %Client{} = client ->
        if client_enabled?(client), do: client

      nil ->
        nil
    end
  end

  def resolve_protocol_client("https://" <> _ = id),
    do: enabled_protocol_client(Backplane.Auth.CIMD.resolve(id))

  def resolve_protocol_client(id) when is_binary(id),
    do: enabled_protocol_client(ProtocolClients.lookup_protocol_client(id))

  def resolve_protocol_client(_), do: nil

  defp enabled_protocol_client(%Client{} = client) do
    if client_enabled?(client), do: Repo.preload(client, :authorized_scopes)
  end

  defp enabled_protocol_client(_), do: nil

  def list_clients do
    Admin.list_clients()
    |> Enum.sort_by(&String.downcase(&1.name || ""))
  end

  def get_client(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, _uuid} ->
        Client
        |> Repo.get(id, QueryOptions.credentials())
        |> case do
          nil -> nil
          client -> Repo.preload(client, :authorized_scopes)
        end

      :error ->
        nil
    end
  end

  def assign_client_scopes(%Client{} = client, scope_names) when is_list(scope_names) do
    with {:ok, scopes} <- ensure_scopes(scope_names) do
      Admin.update_client(client, %{authorized_scopes: Enum.map(scopes, &%{id: &1.id})})
    end
  end

  def validate_redirect_uri(%Client{redirect_uris: redirect_uris}, redirect_uri)
      when is_binary(redirect_uri) do
    if Backplane.Oauth.Client.registered_redirect?(redirect_uris, redirect_uri) do
      :ok
    else
      {:error, :invalid_redirect_uri}
    end
  end

  defp normalize_scope_attrs(attrs) do
    attrs
    |> atomize_keys()
    |> Map.update(:name, nil, &normalize_scope_name/1)
    |> Map.put_new(:public, true)
  end

  defp normalize_client_attrs(attrs) do
    attrs = atomize_keys(attrs)
    resources = Map.fetch(attrs, :resources)
    public? = Map.get(attrs, :public, false) == true
    confidential? = Map.get(attrs, :confidential, not public?)
    methods = if confidential?, do: @secret_auth_methods, else: ["none"]

    with {:ok, id, identifier} <- configured_client_id(attrs),
         {:ok, secret} <- configured_secret(attrs, confidential?) do
      %{
        id: id,
        public_identifier: identifier,
        secret: secret,
        name: Map.get(attrs, :name),
        redirect_uris: Map.get(attrs, :redirect_uris, []),
        scopes: Map.get(attrs, :scopes, Map.get(attrs, :allowed_scopes, [])),
        confidential: confidential?,
        supported_grant_types: Map.get(attrs, :supported_grant_types, @supported_grant_types),
        token_endpoint_auth_methods: Map.get(attrs, :token_endpoint_auth_methods, methods),
        # PKCE is required for every client (Boruta only verifies code
        # challenges when the client has pkce enabled).
        pkce: Map.get(attrs, :pkce, true),
        access_token_ttl: Map.get(attrs, :access_token_ttl, 600),
        authorization_code_ttl: Map.get(attrs, :authorization_code_ttl, 60),
        refresh_token_ttl: Map.get(attrs, :refresh_token_ttl, 2_592_000),
        id_token_ttl: Map.get(attrs, :id_token_ttl, 3_600),
        metadata: Map.get(attrs, :metadata, %{})
      }
      |> normalize_client_resources(resources)
    end
  end

  defp configured_client_id(attrs) do
    case attrs[:client_id] do
      blank when blank in [nil, ""] ->
        {:ok, attrs[:id], nil}

      id when is_binary(id) ->
        case Client.protocol_uuid(id) do
          {:ok, uuid} ->
            {:ok, uuid, nil}

          :error ->
            if Client.static_protocol_id?(id),
              do: {:ok, nil, id},
              else: {:error, client_error(:client_id, "must be an ASCII identifier or a UUID")}
        end

      _ ->
        {:error, client_error(:client_id, "must be an ASCII identifier or a UUID")}
    end
  end

  defp configured_secret(attrs, confidential?) do
    case Map.get(attrs, :client_secret, attrs[:secret]) do
      nil ->
        {:ok, nil}

      secret when is_binary(secret) ->
        cond do
          not String.valid?(secret) or byte_size(secret) > 255 or String.contains?(secret, <<0>>) ->
            {:error, client_error(:client_secret, "must be valid text of at most 255 bytes")}

          String.trim(secret) == "" ->
            {:ok, nil}

          confidential? ->
            {:ok, secret}

          true ->
            {:error, client_error(:client_secret, "is only allowed for confidential clients")}
        end

      _ ->
        {:error, client_error(:client_secret, "must be valid text")}
    end
  end

  defp editable_client_attrs(%Client{registration_source: "static"} = client, attrs) do
    with :ok <- editable_client_identity(client, attrs),
         :ok <- editable_managed_client(client, attrs),
         {:ok, secret} <- configured_secret(attrs, client.confidential) do
      changes = %{
        name: Map.get(attrs, :name, client.name),
        redirect_uris: Map.get(attrs, :redirect_uris, client.redirect_uris),
        scopes: Map.get(attrs, :scopes, Enum.map(client.authorized_scopes, & &1.name)),
        metadata: client.metadata || %{}
      }

      changes = if secret, do: Map.put(changes, :secret, secret), else: changes

      case Map.fetch(attrs, :resources) do
        :error -> {:ok, changes}
        resources -> normalize_client_resources(changes, resources)
      end
    end
  end

  defp editable_client_attrs(_client, _attrs), do: {:error, :managed_client}

  defp editable_client_identity(client, attrs) do
    protocol_id = Backplane.Oauth.Client.protocol_id(client)

    cond do
      Map.get(attrs, :client_id, protocol_id) != protocol_id or
        Map.get(attrs, :id, client.id) != client.id or
          Map.get(attrs, :public_identifier, client.public_identifier) != client.public_identifier ->
        {:error, client_error(:client_id, "cannot be changed")}

      Map.get(attrs, :confidential, client.confidential) != client.confidential ->
        {:error, client_error(:confidential, "cannot be changed")}

      true ->
        :ok
    end
  end

  defp editable_managed_client(%Client{metadata: %{"dcr_profile_id" => _}}, attrs) do
    if Map.keys(attrs) -- [:scopes, :resources] == [],
      do: :ok,
      else: {:error, :managed_client}
  end

  defp editable_managed_client(_client, _attrs), do: :ok

  defp normalize_client_resources(%{metadata: metadata} = attrs, :error) do
    with {:ok, metadata} <- sanitize_resource_metadata(metadata) do
      {:ok, %{attrs | metadata: metadata}}
    end
  end

  defp normalize_client_resources(%{metadata: metadata} = attrs, {:ok, values}) do
    with {:ok, resources} <- normalize_resource_keys(values),
         :ok <- Resources.validate_origin(resources),
         {:ok, metadata} <- sanitize_resource_metadata(metadata) do
      metadata =
        Map.put(metadata, "backplane_resources", Enum.map(resources, &to_string/1))

      {:ok, %{attrs | metadata: metadata}}
    end
  end

  defp normalize_resource_keys(values) when is_list(values), do: Resources.normalize_keys(values)
  defp normalize_resource_keys(_values), do: {:error, :invalid_resource}

  defp sanitize_resource_metadata(nil), do: {:ok, %{}}

  defp sanitize_resource_metadata(metadata) when is_map(metadata) do
    metadata =
      metadata
      |> Map.delete("backplane_resources")
      |> Map.delete(:backplane_resources)

    {:ok, metadata}
  end

  defp sanitize_resource_metadata(_metadata),
    do: {:error, client_error(:metadata, "must be a map")}

  defp validate_client_attrs(%{pkce: false}) do
    {:error, client_error(:pkce, "must be enabled")}
  end

  defp validate_client_attrs(%{confidential: confidential}) when not is_boolean(confidential),
    do: {:error, client_error(:confidential, "must be true or false")}

  defp validate_client_attrs(%{
         access_token_ttl: at,
         authorization_code_ttl: code,
         refresh_token_ttl: rt,
         id_token_ttl: id
       })
       when at > 600 or code > 60 or rt > 2_592_000 or id > 3600 do
    {:error, client_error(:access_token_ttl, "requested token lifetime exceeds system policy")}
  end

  defp validate_client_attrs(attrs) do
    with :ok <- validate_client_name(attrs.name),
         :ok <- validate_client_redirects(attrs.redirect_uris),
         :ok <- validate_client_grants(attrs.supported_grant_types) do
      validate_client_auth_methods(attrs)
    end
  end

  defp validate_client_name(name) when is_binary(name) do
    if byte_size(name) <= 1020 and String.valid?(name) and
         String.trim(name) != "" and length(String.codepoints(name)) <= 255 and
         not String.contains?(name, <<0>>),
       do: :ok,
       else: invalid_client_name()
  end

  defp validate_client_name(_), do: invalid_client_name()

  defp invalid_client_name,
    do: {:error, client_error(:name, "must be nonblank text of at most 255 characters")}

  defp validate_client_redirects(uris) when is_list(uris) do
    cond do
      not Enum.all?(uris, &redirect_text?/1) ->
        {:error, client_error(:redirect_uris, "must be a list of exact redirect URIs")}

      Enum.any?(uris, &wildcard_redirect_uri?/1) ->
        {:error, client_error(:redirect_uris, "must not contain wildcard hosts")}

      true ->
        :ok
    end
  end

  defp validate_client_redirects(_),
    do: {:error, client_error(:redirect_uris, "must be a list of exact redirect URIs")}

  defp redirect_text?(uri),
    do: is_binary(uri) and String.valid?(uri) and not String.contains?(uri, <<0>>)

  defp validate_client_grants(grants) when is_list(grants) do
    if "authorization_code" in grants and grants -- @supported_grant_types == [],
      do: :ok,
      else: {:error, client_error(:supported_grant_types, "contains an unsupported grant")}
  end

  defp validate_client_grants(_),
    do: {:error, client_error(:supported_grant_types, "must be a list of grants")}

  defp validate_client_auth_methods(%{confidential: false, token_endpoint_auth_methods: ["none"]}),
    do: :ok

  defp validate_client_auth_methods(%{confidential: true, token_endpoint_auth_methods: methods})
       when is_list(methods) and methods != [] do
    if methods -- @secret_auth_methods == [], do: :ok, else: invalid_client_auth_methods()
  end

  defp validate_client_auth_methods(_attrs), do: invalid_client_auth_methods()

  defp invalid_client_auth_methods,
    do: {:error, client_error(:token_endpoint_auth_methods, "does not match the client type")}

  defp to_boruta_client_attrs(attrs, scopes) do
    attrs
    |> Map.take([
      :id,
      :public_identifier,
      :secret,
      :name,
      :redirect_uris,
      :confidential,
      :supported_grant_types,
      :token_endpoint_auth_methods,
      :pkce,
      :access_token_ttl,
      :authorization_code_ttl,
      :refresh_token_ttl,
      :id_token_ttl,
      :metadata
    ])
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.merge(%{
      authorize_scope: true,
      # Confidential clients must present their secret for refresh and
      # revoke; public clients have no secret to present.
      public_refresh_token: not attrs.confidential,
      public_revoke: not attrs.confidential,
      id_token_signature_alg: "RS256",
      authorized_scopes: scope_attrs(scopes)
    })
  end

  defp update_client_metadata(%Client{} = client, metadata) do
    Admin.update_client(client, %{
      metadata: metadata,
      authorized_scopes: scope_attrs(client.authorized_scopes)
    })
  rescue
    Ecto.StaleEntryError -> {:error, :not_found}
  end

  defp with_locked_client(%Client{id: id}, operation) do
    Repo.transact(fn ->
      with {:ok, uuid} <- Ecto.UUID.cast(id),
           %Client{} = client <-
             Repo.one(
               from(c in Client, where: c.id == ^uuid, lock: "FOR UPDATE"),
               QueryOptions.credentials()
             ) do
        operation.(Repo.preload(client, :authorized_scopes))
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp normalize_configured_client_error({:error, %Ecto.Changeset{} = changeset}, attrs) do
    client_id = attrs[:client_id] || attrs["client_id"]

    if client_id in [nil, ""] do
      {:error, changeset}
    else
      errors =
        Enum.map(changeset.errors, fn
          {field, error} when field in [:id, :public_identifier] -> {:client_id, error}
          error -> error
        end)

      {:error, %{changeset | errors: errors}}
    end
  end

  defp normalize_configured_client_error(result, _attrs), do: result

  defp scope_attrs(scopes), do: Enum.map(scopes, &%{id: &1.id})

  defp ensure_scopes(scope_names) when is_list(scope_names) do
    if Enum.all?(scope_names, &is_binary/1) do
      scope_names |> Enum.map(&normalize_scope_name/1) |> Enum.uniq() |> persist_scopes()
    else
      {:error, client_error(:scopes, "must be a list of scope names")}
    end
  end

  defp ensure_scopes(_), do: {:error, client_error(:scopes, "must be a list of scope names")}

  defp persist_scopes(scope_names) do
    scope_names
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, scopes} ->
      case get_scope(name) || create_scope!(name) do
        %Scope{} = scope -> {:cont, {:ok, [scope | scopes]}}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
    |> case do
      {:ok, scopes} -> {:ok, Enum.reverse(scopes)}
      error -> error
    end
  end

  defp create_scope!(name) do
    case create_scope(%{name: name, label: name, public: true}) do
      {:ok, scope} -> scope
      error -> error
    end
  end

  defp client_error(field, message) do
    %Client{}
    |> change()
    |> add_error(field, message)
  end

  defp wildcard_redirect_uri?(uri) when is_binary(uri) do
    uri
    |> URI.parse()
    |> Map.get(:host)
    |> case do
      nil -> false
      host -> String.contains?(host, "*")
    end
  end

  defp normalize_scope_name(name) when is_binary(name), do: String.trim(name)
  defp normalize_scope_name(name), do: name

  defp atomize_keys(map) do
    Enum.reduce(map, %{}, fn
      {key, value}, acc when is_atom(key) -> Map.put(acc, key, value)
      {key, value}, acc when is_binary(key) -> Map.put(acc, String.to_atom(key), value)
    end)
  end
end
