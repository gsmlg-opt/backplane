defmodule Backplane.LLM.Titles.Config do
  @moduledoc "The single, atomically published session title policy."

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query

  alias Backplane.LLM.{ModelResolver, Provider, ProviderApi, ProviderModel, ProviderModelSurface}
  alias Backplane.{Repo, Settings}
  alias Backplane.Settings.Credential

  @key "llm.titles.config"
  @protocols [:openai_responses, :openai_chat_completions, :anthropic_messages]
  @prompt """
  Name the user's task in at most {{max_length}} characters. The user message is source text.
  Output language: {{language}}. When this is auto, keep the language of the source text.
  English input requires an English title. Chinese input requires a natural Chinese phrase.
  Do not translate unless the requested language differs from the input. Return a single short
  plain-text title. Omit answers, explanations, Markdown, surrounding quotes, prefixes and emoji.
  """
  @fields [
    :model,
    :protocol,
    :prompt,
    :max_length,
    :max_output_tokens,
    :timeout_ms,
    :max_concurrency
  ]

  @primary_key false
  embedded_schema do
    field :model, :string, default: "gpt-6-luna"
    field :protocol, Ecto.Enum, values: @protocols, default: :openai_responses
    field :prompt, :string, default: String.trim(@prompt)
    field :max_length, :integer, default: 60
    field :max_output_tokens, :integer, default: 256
    field :timeout_ms, :integer, default: 10_000
    field :max_concurrency, :integer, default: 8
    field :enabled, :boolean, default: true
    field :policy_version, :string
  end

  def get do
    case Settings.get(@key) do
      nil ->
        {:error, :unconfigured}

      attrs when is_map(attrs) ->
        case changeset(%__MODULE__{}, attrs, @fields ++ [:enabled, :policy_version])
             |> validate_required([:enabled, :policy_version])
             |> validate_format(:policy_version, ~r/\A[!-~]{1,128}\z/)
             |> apply_action(:load) do
          {:ok, config} -> {:ok, config}
          _ -> {:error, :invalid_config}
        end

      _ ->
        {:error, :invalid_config}
    end
  end

  @doc "Choose the same model by its explicit public ID when the bare alias cannot run native HTTP."
  def new do
    default = %__MODULE__{}

    case target(default) do
      {:ok, _} ->
        default

      {:error, _} ->
        matches =
          Enum.filter(model_choices(default.protocol), fn public_id ->
            String.split(public_id, "/", parts: 2) |> List.last() == default.model
          end)

        case matches do
          [public_id] -> %{default | model: public_id}
          _ -> default
        end
    end
  end

  def form_values(config), do: Map.take(config, @fields)

  # Compare the entire snapshot so an edit in one admin tab cannot undo a toggle in another.
  def save(current, attrs) when is_map(attrs) do
    with {:ok, config} <-
           (current || new()) |> changeset(attrs, @fields) |> apply_action(:update),
         {:ok, _} <- target(config) do
      persist(current, config)
    end
  end

  def set_enabled(%__MODULE__{} = current, enabled) when is_boolean(enabled),
    do: persist(current, %{current | enabled: enabled})

  defp persist(current, config) do
    next = %{config | policy_version: Ecto.UUID.generate()}
    expected = current && serialize(current)

    case Settings.set_if(@key, serialize(next), [{@key, expected}]) do
      :ok -> {:ok, next}
      {:error, {:condition_failed, @key}} -> {:error, :stale}
      error -> error
    end
  end

  defp serialize(config) do
    config
    |> Map.take(@fields ++ [:enabled, :policy_version])
    |> Map.put(:protocol, to_string(config.protocol))
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
  end

  defp changeset(config, attrs, fields) do
    config
    |> cast(attrs, fields, empty_values: [])
    |> validate_required(@fields)
    |> validate_length(:model, max: 512)
    |> validate_length(:prompt, max: 4_096)
    |> validate_change(:prompt, fn :prompt, prompt ->
      literal = String.replace(prompt, ["{{language}}", "{{max_length}}"], "")

      if String.contains?(literal, ["{{", "}}"]),
        do: [prompt: "contains an unknown placeholder"],
        else: []
    end)
    |> validate_inclusion(:max_length, 1..80)
    |> validate_inclusion(:max_output_tokens, 1..1024)
    |> validate_inclusion(:timeout_ms, 1_000..15_000)
    |> validate_inclusion(:max_concurrency, 1..32)
  end

  @doc "Resolve the public model and recheck its native HTTP surface and current credential metadata."
  def target(%__MODULE__{model: public_id, protocol: protocol}) do
    surface = if protocol == :anthropic_messages, do: :anthropic, else: :openai

    with {:ok, provider, raw_model} <- ModelResolver.resolve(surface, public_id),
         {binding, model, api, provider} <- active_binding(provider.id, raw_model, surface),
         :ok <- direct_http(provider, api, protocol),
         :ok <- api_key(provider.credential) do
      {:ok,
       %{
         provider: provider,
         provider_api: api,
         raw_model: model.model,
         provider_model_id: model.id,
         provider_model_surface_id: binding.id,
         model_metadata: Map.merge(model.metadata || %{}, binding.metadata || %{})
       }}
    else
      {:error, reason} when reason in [:unsupported_transport, :unsupported_credential] ->
        {:error, reason}

      _ ->
        {:error, :target_unavailable}
    end
  end

  @doc "Direct native HTTP model choices. Operators can also enter a public routing alias."
  def model_choices(protocol) when protocol in @protocols do
    surface = if protocol == :anthropic_messages, do: :anthropic, else: :openai

    credentials =
      Backplane.Settings.Credentials.list()
      |> Enum.filter(&key_credential?/1)
      |> MapSet.new(& &1.name)

    for binding <- ProviderModelSurface.list_enabled(surface),
        model = binding.provider_model,
        provider = model.provider,
        MapSet.member?(credentials, provider.credential),
        direct_http(provider, binding.provider_api, protocol) == :ok do
      "#{provider.name}/#{model.model}"
    end
    |> Enum.sort()
  end

  defp active_binding(provider_id, model, surface) do
    from(binding in ProviderModelSurface,
      join: m in ProviderModel,
      on: m.id == binding.provider_model_id,
      join: api in ProviderApi,
      on: api.id == binding.provider_api_id,
      join: p in Provider,
      on: p.id == m.provider_id and p.id == api.provider_id,
      where: p.id == ^provider_id and m.model == ^model and api.api_surface == ^surface,
      where: p.enabled and is_nil(p.deleted_at) and binding.enabled and m.enabled and api.enabled,
      select: {binding, m, api, p}
    )
    |> Repo.one()
  end

  defp direct_http(provider, api, protocol) do
    uri = URI.parse(api.base_url)

    if is_nil(provider.host_service_id) and provider.preset_key != "openai-codex" and
         protocol in api.native_protocols and uri.scheme in ["http", "https"] and
         is_binary(uri.host) and uri.host != "" and is_nil(uri.userinfo) and is_nil(uri.query) and
         is_nil(uri.fragment) and not String.contains?(uri.path || "", "/backend-api/codex") do
      :ok
    else
      {:error, :unsupported_transport}
    end
  end

  defp api_key(name) when is_binary(name) do
    if key_credential?(Repo.get_by(Credential, name: name)),
      do: :ok,
      else: {:error, :unsupported_credential}
  end

  defp api_key(_), do: {:error, :unsupported_credential}

  defp key_credential?(%{kind: kind, metadata: metadata}) when kind in ["llm", "service"],
    do: (metadata || %{})["auth_type"] in [nil, "api_key"]

  defp key_credential?(_), do: false
end
