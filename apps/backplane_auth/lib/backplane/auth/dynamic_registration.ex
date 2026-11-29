defmodule Backplane.Auth.DynamicRegistration do
  @moduledoc """
  Registers public OAuth clients against operator-configured names. The names
  select an identity-only registration policy. They carry no trust or grants.
  """

  import Ecto.Changeset
  import Ecto.Query

  alias Backplane.Auth.{OAuth, RateLimit}
  alias Backplane.Oauth.Ecto.Client
  alias Backplane.Repo

  @identity_scopes ~w(openid profile email)
  @grant_types ~w(authorization_code refresh_token)
  @loopback_hosts ["localhost", "127.0.0.1", "::1"]
  @profile_rate_limit 20
  @max_redirects 8

  defmodule Profile do
    @moduledoc false
    use Ecto.Schema

    @primary_key {:id, :binary_id, autogenerate: true}
    @timestamps_opts [type: :utc_datetime_usec]
    schema "oauth_registration_profiles" do
      field :name, :string
      field :enabled, :boolean, default: true
      timestamps()
    end
  end

  def list_profiles, do: Repo.all(from p in Profile, order_by: p.name)

  def get_profile(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Repo.get(Profile, uuid)
      :error -> nil
    end
  end

  def create_profile(attrs) when is_map(attrs) do
    %Profile{}
    |> profile_changeset(attrs)
    |> Repo.insert()
  end

  def update_profile(%Profile{} = profile, attrs) when is_map(attrs) do
    profile
    |> profile_changeset(attrs)
    |> Repo.update()
  end

  def disable_profile(%Profile{} = profile), do: update_profile(profile, %{enabled: false})

  def enabled?, do: Repo.exists?(from p in Profile, where: p.enabled)

  def register(params) when is_map(params) do
    with {:ok, name} <- normalize_name(params["client_name"]),
         {:ok, redirect_uris} <- validate_redirects(params["redirect_uris"]),
         {:ok, grant_types} <- validate_protocol(params),
         {:ok, scopes} <- requested_scopes(Map.get(params, "scope", Enum.join(@identity_scopes, " "))),
         %Profile{id: id} <- Repo.get_by(Profile, name: name, enabled: true),
         :ok <- RateLimit.take("dcr-profile", id, @profile_rate_limit) do
      Repo.transact(fn ->
        case Repo.one(from p in Profile, where: p.id == ^id, lock: "FOR UPDATE") do
          %Profile{name: ^name, enabled: true} = profile ->
            issue_client(profile, redirect_uris, grant_types, scopes)

          _changed ->
            {:error, :unapproved_client}
        end
      end)
    else
      nil -> {:error, :unapproved_client}
      {:error, _reason} = error -> error
    end
  end

  def register(_params), do: {:error, :invalid_client_metadata}

  defp profile_changeset(profile, attrs) do
    profile
    |> cast(attrs, [:name, :enabled])
    |> validate_required([:name, :enabled])
    |> normalize_profile_name()
    |> unique_constraint(:name)
  end

  defp normalize_profile_name(changeset) do
    with {:ok, name} <- fetch_change(changeset, :name) do
      case normalize_name(name) do
        {:ok, normalized} -> put_change(changeset, :name, normalized)
        {:error, _} -> add_error(changeset, :name, "must be between 1 and 128 bytes of text")
      end
    else
      :error -> changeset
    end
  end

  defp normalize_name(name) when is_binary(name) and byte_size(name) in 1..128 do
    if String.valid?(name) and not Regex.match?(~r/[\x00-\x1F\x7F]/, name) do
      case String.trim(name) do
        "" -> {:error, :invalid_client_metadata}
        name -> {:ok, name}
      end
    else
      {:error, :invalid_client_metadata}
    end
  end

  defp normalize_name(_), do: {:error, :invalid_client_metadata}

  defp validate_redirects(values) when is_list(values) and length(values) in 1..@max_redirects do
    if Enum.all?(values, &valid_redirect?/1),
      do: {:ok, Enum.uniq(values)},
      else: {:error, :invalid_redirect_uri}
  end

  defp validate_redirects(_), do: {:error, :invalid_redirect_uri}

  defp valid_redirect?(value) when is_binary(value) and byte_size(value) in 1..2_048 do
    with true <- String.valid?(value) and not String.contains?(value, ["*", "\\"]),
         {:ok, %URI{userinfo: nil, fragment: nil, host: host, scheme: scheme, port: port}} <-
           URI.new(value),
         true <- is_binary(host) and host != "" and port in 1..65_535 do
      scheme == "https" or (scheme == "http" and host in @loopback_hosts)
    else
      _ -> false
    end
  end

  defp valid_redirect?(_), do: false

  defp validate_protocol(params) do
    method = Map.get(params, "token_endpoint_auth_method", "none")
    responses = Map.get(params, "response_types", ["code"])
    grants = Map.get(params, "grant_types", ["authorization_code"])
    supported = [["authorization_code"], @grant_types, Enum.reverse(@grant_types)]

    if method == "none" and responses == ["code"] and grants in supported,
      do: {:ok, Enum.sort(grants)},
      else: {:error, :invalid_client_metadata}
  end

  defp requested_scopes(value) when is_binary(value) and byte_size(value) <= 128 do
    if String.valid?(value) do
      scopes = String.split(value)

      if Enum.all?(scopes, &(&1 in @identity_scopes)),
        do: {:ok, Enum.uniq(scopes)},
        else: {:error, :invalid_scope}
    else
      {:error, :invalid_scope}
    end
  end

  defp requested_scopes(_), do: {:error, :invalid_scope}

  defp issue_client(profile, redirect_uris, grant_types, scopes) do
    attrs = %{
      name: profile.name,
      redirect_uris: redirect_uris,
      scopes: scopes,
      resources: [],
      confidential: false,
      pkce: true,
      supported_grant_types: grant_types ++ ["revoke"],
      token_endpoint_auth_methods: ["none"],
      metadata: %{"dcr_profile_id" => profile.id}
    }

    case OAuth.create_client(attrs) do
      {:ok, %Client{} = client} ->
        {:ok,
         %{
           "client_id" => client.id,
           "client_id_issued_at" => DateTime.to_unix(client.inserted_at),
           "client_name" => client.name,
           "redirect_uris" => client.redirect_uris,
           "grant_types" => grant_types,
           "response_types" => ["code"],
           "token_endpoint_auth_method" => "none",
           "scope" => Enum.join(scopes, " ")
         }}

      _error ->
        {:error, :invalid_client_metadata}
    end
  end
end
