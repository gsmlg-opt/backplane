defmodule Backplane.Embedding do
  @moduledoc """
  Embedding-only provider and model context.
  """

  import Ecto.Query

  alias Backplane.Embedding.Model
  alias Backplane.Embedding.Provider
  alias Backplane.Embedding.ServiceModel
  alias Backplane.Repo
  alias Backplane.Settings.Credentials
  alias Backplane.LLM.{HeaderPolicy, OpenAI.Service}

  @type model_id :: String.t()

  @doc "List active embedding providers with models preloaded."
  @spec list_providers() :: [Provider.t()]
  def list_providers do
    Provider
    |> where([provider], is_nil(provider.deleted_at))
    |> order_by([provider], provider.name)
    |> preload(:models)
    |> Repo.all()
  end

  @doc "List enabled embedding models with active providers preloaded."
  @spec list_enabled_models() :: [Model.t()]
  def list_enabled_models do
    enabled_models()
    |> order_by([model, provider], [provider.name, model.model])
    |> Repo.all()
  end

  @doc """
  Operator choices matching the same prefix precedence as the Embeddings router.
  A retained alias follows its linked service policy, never its old model list.
  """
  def catalog do
    providers = list_providers()
    reserved = MapSet.new(providers, & &1.name)

    legacy =
      for %{enabled: true, llm_provider_id: nil} = provider <- providers,
          legacy_credential?(provider),
          %{enabled: true} = model <- provider.models,
          do: provider.name <> "/" <> model.model

    services = Service.embedding_services()
    aliases = Enum.group_by(providers, & &1.llm_provider_id, & &1.name)

    routes =
      for %{provider: provider} = service <- services,
          prefix <- prefixes(provider, reserved, aliases),
          do: {prefix, service}

    native = for {prefix, service} <- routes, model <- service.models, do: prefix <> "/" <> model
    passthrough = for {prefix, %{policy: :passthrough}} <- routes, do: prefix

    %{models: Enum.sort(Enum.uniq(legacy ++ native)), passthrough: Enum.sort(passthrough)}
  end

  defp prefixes(provider, reserved, aliases) do
    retained = Map.get(aliases, provider.id, [])
    if MapSet.member?(reserved, provider.name), do: retained, else: [provider.name | retained]
  end

  defp legacy_credential?(%{credential: value, host_service_id: id}) when value in [nil, ""],
    do: not is_nil(id)

  defp legacy_credential?(provider), do: Credentials.exists?(provider.credential)

  @doc "Resolve a model and its stored output policy without making a provider request."
  def routed_model(name) do
    case native_route(name) do
      {:ok, route} ->
        ServiceModel.fetch(route)

      :legacy ->
        case get_enabled_model(name) do
          %Model{provider: provider} = model -> if legacy_credential?(provider), do: model
          nil -> nil
        end

      _ ->
        nil
    end
  end

  defp enabled_models do
    Model
    |> join(:inner, [model], provider in assoc(model, :provider))
    |> where(
      [model, provider],
      model.enabled == true and provider.enabled == true and is_nil(provider.deleted_at)
    )
    |> preload([_model, provider], provider: provider)
  end

  @doc "Fetch the enabled registry entry for a provider-qualified model."
  def get_enabled_model(name) when is_binary(name) do
    case String.split(name, "/", parts: 2) do
      [provider, model] -> enabled_model(provider, model)
      _ -> nil
    end
  end

  defp enabled_model(provider_name, raw_model) do
    enabled_models()
    |> where([model, provider], provider.name == ^provider_name and model.model == ^raw_model)
    |> Repo.one()
  end

  @doc "Record verified output sizes only if the probed model has not changed in flight."
  def set_dimensions(model, requested, actual)
      when actual in 1..16_000 and (is_nil(requested) or requested === actual) do
    native = if is_nil(requested), do: actual, else: model.native_dimensions

    case save_sizes(model, requested, native) do
      {:ok, {1, _}} ->
        Backplane.PubSubBroadcaster.broadcast_llm_providers(:llm_providers_changed, %{})
        :ok

      _ ->
        {:error, :embedding_model_changed}
    end
  end

  def set_dimensions(_model, _requested, _actual), do: {:error, :invalid_embedding_dimensions}

  defp save_sizes(%ServiceModel{} = model, requested, native),
    do: ServiceModel.save(model, requested, native)

  defp save_sizes(%Model{} = model, requested, native) do
    result =
      Model
      |> where([m], m.id == ^model.id and m.updated_at == ^model.updated_at)
      |> Repo.update_all(
        set: [
          output_dimensions: requested,
          native_dimensions: native,
          updated_at: DateTime.utc_now()
        ]
      )

    {:ok, result}
  end

  @doc "Get a single embedding model whose provider is still active."
  @spec get_model(binary()) :: Model.t() | nil
  def get_model(id) do
    Model
    |> join(:inner, [model], provider in assoc(model, :provider))
    |> where([_model, provider], is_nil(provider.deleted_at))
    |> preload([_model, provider], provider: provider)
    |> Repo.get(id)
  end

  @doc "Create an embedding provider and its first model."
  @spec create_provider_with_model(map()) ::
          {:ok, %{provider: Provider.t(), model: Model.t()}} | {:error, map()}
  def create_provider_with_model(attrs) do
    Repo.transaction(fn ->
      with {:ok, provider} <-
             %Provider{}
             |> Provider.changeset(provider_attrs(attrs))
             |> Repo.insert(),
           {:ok, model} <-
             %Model{}
             |> Model.changeset(model_attrs(provider, attrs))
             |> Repo.insert() do
        %{provider: provider, model: model}
      else
        {:error, %Ecto.Changeset{} = changeset} -> Repo.rollback(changeset_errors(changeset))
      end
    end)
  end

  @doc "Update an embedding provider and one of its models together."
  @spec update_provider_with_model(Model.t(), map()) ::
          {:ok, %{provider: Provider.t(), model: Model.t()}} | {:error, map()}
  def update_provider_with_model(%Model{} = model, attrs) do
    Repo.transaction(fn ->
      model = Repo.preload(model, :provider)

      with %Provider{} = provider <- model.provider,
           {:ok, provider} <-
             provider
             |> Provider.changeset(provider_attrs(attrs, provider))
             |> Repo.update(),
           {:ok, model} <-
             model
             |> Model.changeset(model_attrs(provider, attrs))
             |> Repo.update() do
        %{provider: provider, model: %{model | provider: provider}}
      else
        {:error, %Ecto.Changeset{} = changeset} -> Repo.rollback(changeset_errors(changeset))
        _ -> Repo.rollback(%{"provider" => "not found"})
      end
    end)
  end

  @doc "Soft-delete an embedding provider and exclude its models from resolution."
  @spec soft_delete_provider(Provider.t()) :: {:ok, Provider.t()} | {:error, Ecto.Changeset.t()}
  def soft_delete_provider(%Provider{} = provider) do
    provider
    |> Ecto.Changeset.change(
      deleted_at: DateTime.utc_now(),
      enabled: false,
      outbound_proxy_id: nil
    )
    |> Repo.update()
  end

  @doc "Resolve `provider/model` to an enabled embedding provider and raw model id."
  @spec resolve_model(model_id()) :: {:ok, Provider.t(), String.t()} | {:error, :no_provider}
  def resolve_model(model_id) when is_binary(model_id) do
    case native_route(model_id) do
      {:ok, route} ->
        {:ok, linked_provider(model_id, route), route.raw_model}

      :legacy ->
        resolve_legacy_model(model_id)

      _ ->
        {:error, :no_provider}
    end
  end

  @doc "Limit legacy dispatch to standalone embedding connections."
  def resolve_legacy_model(model_id) do
    case get_enabled_model(model_id) do
      %Model{provider: %Provider{llm_provider_id: nil} = provider, model: raw} ->
        if legacy_credential?(provider), do: {:ok, provider, raw}, else: {:error, :no_provider}

      _ ->
        {:error, :no_provider}
    end
  end

  @doc "Resolve native Embeddings, giving retained connection prefixes precedence."
  def native_route(model_id) when is_binary(model_id) do
    case String.split(model_id, "/", parts: 2) do
      [provider_name, raw_model] ->
        legacy =
          Provider
          |> where([provider], provider.name == ^provider_name and is_nil(provider.deleted_at))
          |> Repo.one()

        linked_route(legacy, raw_model, model_id)

      _ ->
        Service.resolve(:embeddings, model_id)
    end
  end

  def native_route(_model_id), do: :not_configured

  defp linked_route(nil, _raw_model, requested_model),
    do: Service.resolve(:embeddings, requested_model)

  defp linked_route(%{llm_provider_id: nil}, _raw_model, _requested_model), do: :legacy

  defp linked_route(legacy, raw_model, requested_model) do
    case Backplane.LLM.Provider.get(legacy.llm_provider_id) do
      nil ->
        {:error, :model_unavailable}

      provider ->
        case Service.resolve(:embeddings, provider.name <> "/" <> raw_model) do
          {:ok, route} -> {:ok, %{route | requested_model: requested_model}}
          error -> error
        end
    end
  end

  defp linked_provider(model_id, route) do
    name =
      if model_id == route.raw_model,
        do: route.provider.name,
        else: hd(String.split(model_id, "/", parts: 2))

    %Provider{
      name: name,
      llm_provider_id: route.provider.id,
      credential: route.provider.credential,
      base_url: route.api.base_url,
      default_headers:
        HeaderPolicy.merge_defaults(
          route.provider.default_headers,
          route.api.default_headers,
          surface: :openai_native
        )
        |> Map.new()
    }
  end

  @doc "Build OpenAI-compatible embedding auth headers for a provider."
  @spec build_auth_headers(Provider.t()) :: {:ok, [{String.t(), String.t()}]} | {:error, atom()}
  def build_auth_headers(%Provider{llm_provider_id: id}) when is_binary(id) do
    with %Backplane.LLM.Provider{enabled: true, deleted_at: nil} = provider <-
           Backplane.LLM.Provider.get(id),
         %Backplane.LLM.ProviderApi{enabled: true} = api <-
           Repo.get_by(Backplane.LLM.ProviderApi, provider_id: id, api_surface: :openai) do
      Service.auth_headers(%{provider: provider, api: api})
    else
      _ -> {:error, :credential_unavailable}
    end
  end

  def build_auth_headers(%Provider{host_service_id: id, credential: credential} = provider)
      when is_binary(id) and credential in [nil, ""] do
    {:ok, default_header_pairs(provider.default_headers)}
  end

  def build_auth_headers(%Provider{} = provider) do
    case Credentials.fetch_with_meta(provider.credential) do
      {:ok, token, meta} ->
        headers =
          [{"authorization", "Bearer #{token}"}] ++
            meta.extra_headers ++
            default_header_pairs(provider.default_headers)

        {:ok, headers}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Render the stable model id used by memory.embed_model."
  @spec model_id(Model.t()) :: String.t()
  def model_id(%Model{provider: %Provider{} = provider} = model),
    do: "#{provider.name}/#{model.model}"

  defp provider_attrs(attrs, provider \\ %Provider{}) do
    %{
      name: attrs["name"],
      credential: attrs["credential"],
      host_service_id: blank_to_nil(attrs["host_service_id"]),
      outbound_proxy_id: Map.get(attrs, "outbound_proxy_id", provider.outbound_proxy_id),
      base_url: attrs["base_url"],
      enabled: truthy?(attrs["enabled"]),
      default_headers: decode_json_map(attrs["default_headers"])
    }
  end

  defp model_attrs(provider, attrs) do
    %{
      provider_id: provider.id,
      model: attrs["model"],
      display_name: blank_to_nil(attrs["display_name"]),
      enabled: truthy?(attrs["model_enabled"]),
      metadata: decode_json_map(attrs["metadata"])
    }
  end

  defp default_header_pairs(headers) when is_map(headers) do
    Enum.map(headers, fn {key, value} -> {to_string(key), to_string(value)} end)
  end

  defp default_header_pairs(_headers), do: []

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp truthy?(value) when value in [true, "true", "on", "1", 1], do: true
  defp truthy?(_), do: false

  defp decode_json_map(value) when value in [nil, ""], do: %{}

  defp decode_json_map(value) do
    case Formata.JSON.decode(value) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp changeset_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Enum.reduce(opts, message, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
    |> Map.new(fn {key, messages} -> {Atom.to_string(key), Enum.join(messages, ", ")} end)
  end
end
