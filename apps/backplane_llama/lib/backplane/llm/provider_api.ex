defmodule Backplane.LLM.ProviderApi do
  @moduledoc """
  API surface configuration for an LLM provider.

  One provider can expose independent OpenAI-compatible, Anthropic Messages,
  and Google GenerateContent surfaces.
  """

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query

  alias Backplane.LLM.Provider
  alias Backplane.LLM.ProviderModelSurface
  alias Backplane.Repo

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]

  schema "llm_provider_apis" do
    field(:api_surface, Ecto.Enum, values: [:openai, :anthropic, :google, :antigravity])

    field(:native_protocols, {:array, Ecto.Enum},
      values: [
        :openai_chat_completions,
        :openai_responses,
        :anthropic_messages,
        :google_generate_content,
        :google_antigravity
      ],
      default: []
    )

    field(:base_url, :string)
    field(:enabled, :boolean, default: true)
    field(:default_headers, :map, default: %{})
    field(:backend_config, :map, default: %{})
    field(:model_discovery_enabled, :boolean, default: true)
    field(:model_discovery_path, :string)
    field(:last_discovered_at, :utc_datetime_usec)
    field(:responses_websocket, :boolean, default: false)
    field(:responses_lifecycle, :boolean, default: false)
    field(:responses_route_ttl_seconds, :integer, default: 86_400)

    belongs_to(:provider, Provider, type: :binary_id)
    has_many(:model_surfaces, ProviderModelSurface, foreign_key: :provider_api_id)

    timestamps()
  end

  @required_fields ~w(provider_id api_surface base_url)a
  @optional_fields ~w(native_protocols enabled default_headers backend_config model_discovery_enabled model_discovery_path last_discovered_at responses_websocket responses_lifecycle responses_route_ttl_seconds)a

  @doc "Changeset for creating or updating a provider API surface."
  def changeset(api, attrs) do
    api
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> update_change(:base_url, &trim_trailing_slash/1)
    |> put_default_native_protocols(attrs)
    |> configure_host_service()
    |> validate_required(@required_fields)
    |> validate_native_protocols()
    |> validate_google_version()
    |> Provider.validate_api_url(:base_url)
    |> validate_default_headers()
    |> validate_backend_config()
    |> validate_responses_websocket()
    |> validate_responses_lifecycle()
    |> validate_number(:responses_route_ttl_seconds,
      greater_than_or_equal_to: 60,
      less_than_or_equal_to: 2_592_000
    )
    |> validate_required([
      :responses_route_ttl_seconds,
      :responses_lifecycle,
      :responses_websocket
    ])
    |> foreign_key_constraint(:provider_id)
    |> unique_constraint([:provider_id, :api_surface])
  end

  @doc "Create a provider API surface."
  @spec create(map()) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def create(attrs) do
    result =
      %__MODULE__{}
      |> changeset(attrs)
      |> Repo.insert()

    broadcast_on_ok(result)
  end

  @doc "Update a provider API surface."
  @spec update(t(), map()) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def update(%__MODULE__{} = api, attrs) do
    result =
      api
      |> changeset(attrs)
      |> Repo.update()

    broadcast_on_ok(result)
  end

  @doc "List enabled provider API surfaces with providers preloaded."
  @spec list_enabled() :: [t()]
  def list_enabled do
    __MODULE__
    |> join(:inner, [api], provider in assoc(api, :provider))
    |> where(
      [api, provider],
      api.enabled == true and provider.enabled == true and is_nil(provider.deleted_at)
    )
    |> preload([_api, provider], provider: provider)
    |> Repo.all()
  end

  @doc "List provider API surfaces for a provider."
  @spec list_for_provider(binary()) :: [t()]
  def list_for_provider(provider_id) do
    __MODULE__
    |> where([api], api.provider_id == ^provider_id)
    |> order_by([api], api.api_surface)
    |> Repo.all()
  end

  @doc "Fetch a provider API surface by id."
  @spec get(binary()) :: t() | nil
  def get(id), do: Repo.get(__MODULE__, id)

  defp trim_trailing_slash(url) when is_binary(url), do: String.trim_trailing(url, "/")
  defp trim_trailing_slash(url), do: url

  defp provider_for(changeset) do
    case get_field(changeset, :provider_id) do
      id when is_binary(id) -> Repo.get(Provider, id)
      _ -> nil
    end
  end

  defp configure_host_service(changeset) do
    case provider_for(changeset) do
      %Provider{host_service_id: id} when is_binary(id) ->
        case Backplane.LLM.HostServices.get(id) do
          nil ->
            add_error(changeset, :provider_id, "host service not found")

          service ->
            protocols = get_field(changeset, :native_protocols) || []
            enabled = get_field(changeset, :enabled)

            endpoint_protocols =
              case get_field(changeset, :api_surface) do
                :openai -> [:openai_chat_completions, :openai_responses]
                :anthropic -> [:anthropic_messages]
                _ -> []
              end

            changeset =
              if enabled and
                   not Enum.all?(protocols, &Map.has_key?(service.endpoints, to_string(&1))),
                 do:
                   add_error(changeset, :native_protocols, "must be declared by the host service"),
                 else: changeset

            changeset =
              Enum.reduce([:responses_websocket, :responses_lifecycle], changeset, fn field,
                                                                                      acc ->
                if get_field(acc, field),
                  do: add_error(acc, field, "is unavailable for host services"),
                  else: acc
              end)

            changeset
            |> put_change(
              :base_url,
              Enum.find_value(protocols, &service.endpoints[to_string(&1)]) ||
                Enum.find_value(endpoint_protocols, &service.endpoints[to_string(&1)]) ||
                Enum.find_value(
                  ~w(openai_chat_completions openai_responses anthropic_messages),
                  &service.endpoints[&1]
                )
            )
            |> put_change(:model_discovery_enabled, false)
            |> put_change(:model_discovery_path, nil)
        end

      _ ->
        changeset
    end
  end

  defp validate_responses_websocket(changeset) do
    if get_field(changeset, :responses_websocket) == true and
         (get_field(changeset, :api_surface) != :openai or
            :openai_responses not in (get_field(changeset, :native_protocols) || [])) do
      add_error(changeset, :responses_websocket, "requires native OpenAI Responses")
    else
      changeset
    end
  end

  defp validate_responses_lifecycle(changeset) do
    if get_field(changeset, :responses_lifecycle) == true and
         (get_field(changeset, :api_surface) != :openai or
            :openai_responses not in (get_field(changeset, :native_protocols) || [])) do
      add_error(changeset, :responses_lifecycle, "requires native OpenAI Responses")
    else
      changeset
    end
  end

  defp put_default_native_protocols(changeset, attrs) do
    if not is_nil(changeset.data.id) or Map.has_key?(attrs, :native_protocols) or
         Map.has_key?(attrs, "native_protocols"),
       do: changeset,
       else: put_missing_native_protocols(changeset)
  end

  defp put_missing_native_protocols(changeset) do
    case fetch_change(changeset, :native_protocols) do
      {:ok, _protocols} ->
        changeset

      :error ->
        case get_field(changeset, :native_protocols) do
          protocols when is_list(protocols) and protocols != [] ->
            changeset

          _ ->
            case get_field(changeset, :api_surface) do
              :openai -> put_change(changeset, :native_protocols, [:openai_chat_completions])
              :anthropic -> put_change(changeset, :native_protocols, [:anthropic_messages])
              :google -> put_change(changeset, :native_protocols, [:google_generate_content])
              :antigravity -> put_change(changeset, :native_protocols, [:google_antigravity])
              _ -> changeset
            end
        end
    end
  end

  defp validate_native_protocols(changeset) do
    validate_change(changeset, :native_protocols, fn :native_protocols, protocols ->
      api_surface = get_field(changeset, :api_surface)

      allowed =
        case api_surface do
          :openai -> [:openai_chat_completions, :openai_responses]
          :anthropic -> [:anthropic_messages]
          :google -> [:google_generate_content]
          :antigravity -> [:google_antigravity]
          _ -> []
        end

      if Enum.all?(protocols, &(&1 in allowed)) do
        []
      else
        [native_protocols: "must use protocols from the selected API family"]
      end
    end)
  end

  defp validate_default_headers(changeset) do
    validate_change(changeset, :default_headers, fn
      :default_headers, headers when is_map(headers) -> []
      :default_headers, _headers -> [default_headers: "must be a map"]
    end)
  end

  defp validate_backend_config(changeset) do
    validate_change(changeset, :backend_config, fn
      :backend_config, config when is_map(config) -> backend_config_errors(config, changeset)
      :backend_config, _config -> [backend_config: "must be a map"]
    end)
  end

  defp backend_config_errors(config, changeset) do
    allowed = ~w(project_id user_agent client_version)
    keys = Map.keys(config)

    cond do
      get_field(changeset, :api_surface) != :antigravity and map_size(config) > 0 ->
        [backend_config: "is only supported for Antigravity APIs"]

      Enum.any?(keys, &(not is_binary(&1) or &1 not in allowed)) ->
        [backend_config: "contains an unsupported key"]

      invalid_project?(config["project_id"]) ->
        [backend_config: "project_id must be a safe identifier"]

      invalid_header_value?(config["user_agent"]) ->
        [backend_config: "user_agent must be a safe header value"]

      invalid_header_value?(config["client_version"]) ->
        [backend_config: "client_version must be a safe header value"]

      true ->
        []
    end
  end

  defp invalid_project?(nil), do: false

  defp invalid_project?(value) when is_binary(value),
    do: not Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._:-]{0,254}\z/, value)

  defp invalid_project?(_value), do: true

  defp invalid_header_value?(nil), do: false

  defp invalid_header_value?(value) when is_binary(value),
    do:
      value == "" or byte_size(value) > 256 or not String.valid?(value) or
        String.contains?(value, ["\r", "\n"])

  defp invalid_header_value?(_value), do: true

  defp validate_google_version(changeset) do
    if get_field(changeset, :api_surface) == :google do
      validate_change(changeset, :base_url, fn :base_url, base_url ->
        path = URI.parse(base_url).path || ""

        if String.ends_with?(String.trim_trailing(path, "/"), "/v1beta"),
          do: [],
          else: [base_url: "must end with /v1beta for Google GenerateContent"]
      end)
    else
      changeset
    end
  end

  defp broadcast_on_ok({:ok, _} = result) do
    Backplane.PubSubBroadcaster.broadcast_llm_providers(:llm_providers_changed, %{})
    result
  end

  defp broadcast_on_ok(result), do: result
end
