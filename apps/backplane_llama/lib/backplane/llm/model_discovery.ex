defmodule Backplane.LLM.ModelDiscovery do
  @moduledoc """
  Discovers models from a configured Provider API.
  """

  import Ecto.Query

  alias Backplane.LLM.{
    CodexVersion,
    CredentialPlug,
    Provider,
    ProviderApi,
    ProviderModel,
    ProviderModelSurface
  }

  alias Backplane.Repo
  alias Backplane.AiProtocol.Antigravity
  alias Backplane.HTTPClient
  alias Backplane.OutboundProxies
  alias Backplane.LLM.Google.RequestTarget
  alias Backplane.Settings.Credential
  alias Backplane.Settings.Credentials

  defmodule ModelDetail do
    @moduledoc false

    defstruct [:id, :metadata]

    @type t :: %__MODULE__{id: String.t(), metadata: map()}
  end

  @discovery_stale_key "backplane_discovery_stale"
  @request_timeout_ms 30_000
  @max_google_pages 1_000
  # Google gates Gemini 4 and 3.8 model visibility on the Antigravity CLI identity.
  @default_antigravity_user_agent "antigravity/cli/1.5.11 (aidev_client; os_type=linux; arch=amd64)"

  @type discovery_result :: %{
          discovered: non_neg_integer(),
          created: non_neg_integer(),
          updated: non_neg_integer(),
          errors: [String.t()]
        }

  @doc "Reload models from the provider’s configured discovery API."
  @spec reload_provider(Provider.t()) :: discovery_result()
  def reload_provider(%Provider{apis: %Ecto.Association.NotLoaded{}} = provider) do
    case Provider.get(provider.id) do
      %Provider{} = provider -> reload_provider(provider)
      nil -> empty_result()
    end
  end

  def reload_provider(%Provider{} = provider) do
    case discovery_api(provider) do
      nil -> empty_result()
      api -> reload_api(provider, api)
    end
  end

  @doc "Select one enabled catalog, preferring OpenAI when legacy settings have multiple sources."
  def discovery_api(%Provider{apis: apis}) when is_list(apis) do
    apis
    |> Enum.filter(fn api ->
      api.enabled and api.model_discovery_enabled and not blank?(api.model_discovery_path)
    end)
    |> Enum.min_by(&discovery_priority/1, fn -> nil end)
  end

  @doc false
  def discovery_priority(api), do: {api.api_surface != :openai, api.api_surface}

  @doc "Reload models for one provider API surface."
  @spec reload_api(Provider.t(), ProviderApi.t()) :: discovery_result()
  def reload_api(%Provider{} = provider, %ProviderApi{} = api) do
    case reload_api_with_details(provider, api) do
      {:ok, %{summary: summary}} -> summary
      {:error, summary} -> summary
    end
  end

  @doc "Reload one Codex API and return the exact accepted upstream model descriptors."
  def reload_codex_api(%Provider{} = provider, %ProviderApi{} = api) do
    if openai_codex_oauth_api?(provider, api) and :openai_responses in api.native_protocols do
      reload_api_with_details(provider, api)
    else
      {:error, add_error(empty_result(), "openai: not an OpenAI Codex Responses API")}
    end
  end

  defp reload_api_with_details(%Provider{host_service_id: id}, _api) when is_binary(id) do
    {:error, add_error(empty_result(), "host services use explicitly configured models")}
  end

  defp reload_api_with_details(provider, api) do
    # Resolving OAuth headers can refresh and persist the credential. Complete that
    # before capturing the generation that guards the upstream request and writes.
    with {:ok, provider, api, _generation} <- discovery_generation(provider.id, api.id),
         {:ok, _headers} <- discovery_headers(provider, api),
         {:ok, provider, api, generation} <- discovery_generation(provider.id, api.id),
         {:ok, model_details} <- discover_model_details(provider, api),
         :ok <- ensure_discovery_generation(generation) do
      case persist_models(provider, api, model_details, generation) do
        %{errors: []} = result ->
          {:ok,
           %{
             summary: Map.take(result, [:discovered, :created, :updated, :errors]),
             models: Enum.map(model_details, & &1.metadata),
             api_updated_at: result.api_updated_at
           }}

        result ->
          {:error, Map.take(result, [:discovered, :created, :updated, :errors])}
      end
    else
      {:error, reason} ->
        {:error, add_error(empty_result(), "#{api.api_surface}: #{format_error(reason)}")}
    end
  end

  defp discover_model_details(provider, api) do
    with {:ok, proxy} <- OutboundProxies.resolve(provider) do
      discover_model_details(provider, api, proxy)
    end
  end

  defp discover_model_details(provider, api, proxy) do
    cond do
      openai_codex_oauth_api?(provider, api) ->
        emit_discovery_started(provider, :remote)

        with {:ok, headers} <- discovery_headers(provider, api),
             {:ok, response} <- get_models(api, headers, proxy, codex: true) do
          case parse_codex_model_details(response.body) do
            {:ok, details} ->
              emit_discovery_completed(provider, :remote, details)
              {:ok, details}

            {:error, reason} ->
              emit_discovery_failed(provider, :remote, reason)
              {:error, reason}
          end
        else
          {:error, reason} ->
            emit_discovery_failed(provider, :remote, reason)
            {:error, reason}
        end

      api.api_surface == :google ->
        with {:ok, headers} <- discovery_headers(provider, api),
             {:ok, details} <- get_google_model_pages(api, headers, proxy) do
          {:ok, details}
        end

      api.api_surface == :antigravity ->
        backend_config = api.backend_config || %{}

        with {:ok, headers} <- discovery_headers(provider, api),
             {:ok, request} <-
               Antigravity.build_request(:fetch_available_models, %{},
                 project: backend_config["project_id"],
                 user_agent: backend_config["user_agent"] || @default_antigravity_user_agent,
                 client_version: backend_config["client_version"]
               ),
             {:ok, response} <- post_antigravity_models(api, headers, request, proxy),
             {:ok, details} <- parse_antigravity_model_details(response.body, api) do
          {:ok, details}
        end

      true ->
        with {:ok, headers} <- discovery_headers(provider, api),
             {:ok, response} <- get_models(api, headers, proxy),
             {:ok, details} <- parse_model_details(response.body) do
          {:ok, enrich_model_details(provider, api, headers, details, proxy)}
        end
    end
  end

  defp enrich_model_details(_provider, _api, _headers, [], _proxy), do: []

  defp enrich_model_details(%Provider{preset_key: "ollama"}, api, headers, details, proxy) do
    url = native_discovery_url(api, "/api/show")

    Enum.map(details, fn detail ->
      options =
        Keyword.put(supplemental_http_options(url, headers, proxy), :json, %{model: detail.id})

      case HTTPClient.post(url, options) do
        {:ok, %{status: status, body: body}} when status in 200..299 and is_map(body) ->
          if is_map(body["model_info"]) or is_map(body["details"]) or
               is_list(body["capabilities"]) do
            put_supplemental_metadata(detail, "ollama", body)
          else
            detail
          end

        _ ->
          detail
      end
    end)
  end

  defp enrich_model_details(%Provider{preset_key: "sglang"}, api, headers, details, proxy) do
    case get_sglang_model_info(api, headers, proxy) do
      {:ok, %{status: status, body: body}} when status in 200..299 and is_map(body) ->
        sole_model? = length(details) == 1

        Enum.map(details, fn detail ->
          if sglang_model_matches?(detail, body, sole_model?) do
            put_supplemental_metadata(detail, "sglang", body)
          else
            detail
          end
        end)

      _ ->
        details
    end
  end

  defp enrich_model_details(_provider, _api, _headers, details, _proxy), do: details

  defp get_sglang_model_info(api, headers, proxy) do
    url = native_discovery_url(api, "/model_info")

    case HTTPClient.get(url, supplemental_http_options(url, headers, proxy)) do
      {:ok, %{status: status}} when status in [404, 405] ->
        fallback_url = native_discovery_url(api, "/get_model_info")
        HTTPClient.get(fallback_url, supplemental_http_options(fallback_url, headers, proxy))

      result ->
        result
    end
  end

  defp sglang_model_matches?(detail, %{"served_model_name" => served_name}, _sole_model?) do
    detail.id == served_name
  end

  defp sglang_model_matches?(detail, %{"model_path" => model_path}, sole_model?)
       when is_binary(model_path) and model_path != "" do
    sole_model? or detail.id == model_path
  end

  defp sglang_model_matches?(_detail, _body, _sole_model?), do: false

  defp put_supplemental_metadata(detail, key, body) do
    %{detail | metadata: Map.put(detail.metadata, key, body)}
  end

  defp native_discovery_url(api, endpoint) do
    uri = URI.parse(api.base_url)

    path =
      (uri.path || "")
      |> String.trim_trailing("/")
      |> String.replace(~r{/v1$}, "")

    %{uri | path: path <> endpoint, query: nil, fragment: nil}
    |> URI.to_string()
  end

  defp supplemental_http_options(url, headers, proxy) do
    url
    |> http_options(headers, proxy)
    |> Keyword.put(:redirect, false)
    |> Keyword.put(:retry, false)
  end

  defp emit_discovery_started(provider, source) do
    :telemetry.execute(
      [:backplane, :codex, :models, :discovery, :started],
      %{},
      discovery_metadata(provider, source)
    )
  end

  defp emit_discovery_completed(provider, source, details) do
    :telemetry.execute(
      [:backplane, :codex, :models, :discovery, :completed],
      %{count: length(details)},
      discovery_metadata(provider, source)
    )
  end

  defp emit_discovery_failed(provider, source, reason) do
    :telemetry.execute(
      [:backplane, :codex, :models, :discovery, :failed],
      %{},
      provider
      |> discovery_metadata(source)
      |> Map.put(:error_class, format_error(reason))
    )
  end

  defp discovery_metadata(provider, source) do
    %{
      provider_id: provider.id,
      provider_name: provider.name,
      endpoint: "models",
      source: source
    }
  end

  defp openai_codex_oauth_api?(%Provider{} = provider, %ProviderApi{} = api) do
    provider.preset_key == "openai-codex" and
      api.api_surface == :openai and
      credential_auth_type(provider.credential) == "openai_oauth"
  end

  defp credential_auth_type(nil), do: nil

  defp credential_auth_type(name) do
    Credentials.list()
    |> Enum.find(&(&1.name == name))
    |> case do
      nil -> nil
      cred -> credential_metadata_auth_type(cred.metadata)
    end
  end

  defp credential_metadata_auth_type(metadata) when is_map(metadata) do
    Map.get(metadata, "auth_type") || Map.get(metadata, :auth_type) || "api_key"
  end

  defp credential_metadata_auth_type(_metadata), do: "api_key"

  defp discovery_headers(provider, api) do
    if openai_codex_oauth_api?(provider, api) do
      codex_discovery_headers(provider, api)
    else
      generic_discovery_headers(provider, api)
    end
  end

  defp codex_discovery_headers(provider, api) do
    with {:ok, token, meta} <- Credentials.fetch_with_meta(provider.credential) do
      {replace_headers, default_headers} =
        CredentialPlug.codex_headers(
          token,
          meta,
          provider.default_headers,
          api.default_headers
        )

      headers =
        replace_headers
        |> Enum.reject(fn {_name, value} -> is_nil(value) end)
        |> put_default_headers(default_headers)

      {:ok, put_header_new(headers, "content-type", "application/json")}
    end
  end

  defp generic_discovery_headers(provider, api) do
    with {:ok, auth_headers} <- CredentialPlug.build_auth_headers(provider, api.api_surface, api) do
      headers = Enum.reject(auth_headers, fn {_name, value} -> is_nil(value) end)
      {:ok, put_header_new(headers, "content-type", "application/json")}
    end
  end

  defp put_default_headers(headers, defaults) do
    Enum.reduce(defaults, headers, fn {name, value}, acc ->
      put_header_new(acc, String.downcase(to_string(name)), to_string(value))
    end)
  end

  defp put_header_new(headers, key, value) do
    if Enum.any?(headers, fn {header, _value} -> String.downcase(header) == key end) do
      headers
    else
      [{key, value} | headers]
    end
  end

  defp get_models(api, headers, proxy, opts \\ []) do
    url = discovery_url(api)

    url = if Keyword.get(opts, :codex, false), do: put_codex_client_version(url), else: url

    url
    |> HTTPClient.get(http_options(url, headers, proxy))
    |> case do
      {:ok, %{status: status} = response} when status in 200..299 -> {:ok, response}
      {:ok, %{status: status}} -> {:error, "HTTP #{status}"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp get_google_model_pages(api, headers, proxy) do
    do_get_google_model_pages(api, headers, proxy, nil, %{}, [], 0)
  end

  defp post_antigravity_models(api, auth_headers, request, proxy) do
    url = String.trim_trailing(api.base_url, "/") <> request.path

    headers =
      request.headers ++
        Enum.reject(auth_headers, fn {name, _value} ->
          String.downcase(to_string(name)) in ~w(x-api-key api-key x-goog-api-key proxy-authorization cookie x-goog-user-project x-machine-session-id x-client-name x-client-version user-agent content-type accept)
        end)

    url
    |> HTTPClient.post(
      http_options(url, headers, proxy)
      |> Keyword.put(:json, request.body)
      |> Keyword.put(:redirect, false)
      |> Keyword.put(:retry, false)
    )
    |> case do
      {:ok, %{status: status} = response} when status in 200..299 -> {:ok, response}
      {:ok, %{status: status}} -> {:error, "HTTP #{status}"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_antigravity_model_details(body, api) when is_map(body) do
    case Antigravity.models(body) do
      models when is_map(models) and map_size(models) > 0 ->
        models
        |> Enum.map(fn {id, metadata} -> antigravity_model_detail(id, metadata, api) end)
        |> Enum.reduce_while({:ok, []}, fn
          %ModelDetail{} = detail, {:ok, details} -> {:cont, {:ok, [detail | details]}}
          nil, _acc -> {:halt, {:error, :invalid_model_list}}
        end)
        |> case do
          {:ok, details} -> {:ok, details |> Enum.reverse() |> Enum.uniq_by(& &1.id)}
          error -> error
        end

      _ ->
        {:error, :empty_model_list}
    end
  end

  defp parse_antigravity_model_details(_body, _api), do: {:error, :invalid_model_list}

  defp antigravity_model_detail(id, metadata, api)
       when is_binary(id) and is_map(metadata) do
    if Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9._:-]{0,254}\z/, id) do
      metadata =
        metadata
        |> normalize_metadata()
        |> Map.put("provenance", "antigravity_fetch_available_models")
        |> Map.put("provider_api_id", api.id)

      %ModelDetail{id: id, metadata: metadata}
    end
  end

  defp antigravity_model_detail(_id, _metadata, _api), do: nil

  @spec do_get_google_model_pages(
          ProviderApi.t(),
          term(),
          Backplane.HTTPClient.Proxy.t() | nil,
          String.t() | nil,
          map(),
          [ModelDetail.t()],
          non_neg_integer()
        ) :: {:ok, [ModelDetail.t()]} | {:error, term()}
  defp do_get_google_model_pages(
         _api,
         _headers,
         _proxy,
         _token,
         _seen,
         _details,
         @max_google_pages
       ),
       do: {:error, :too_many_model_pages}

  defp do_get_google_model_pages(api, headers, proxy, token, seen, details, page_count) do
    url = google_page_url(discovery_url(api), token)

    case HTTPClient.get(url, google_http_options(url, headers, proxy)) do
      {:ok, %{status: status, body: body}} when status in 200..299 and is_map(body) ->
        with {:ok, page_details} <- parse_google_model_details(body, api),
             {:ok, next_token} <- google_next_page_token(body, seen) do
          details = details ++ page_details

          case next_token do
            nil ->
              if details == [],
                do: {:error, :empty_model_list},
                else: {:ok, Enum.uniq_by(details, & &1.id)}

            token ->
              do_get_google_model_pages(
                api,
                headers,
                proxy,
                token,
                Map.put(seen, token, true),
                details,
                page_count + 1
              )
          end
        end

      {:ok, %{status: status}} ->
        {:error, "HTTP #{status}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp google_page_url(url, nil), do: url

  defp google_page_url(url, token) do
    uri = URI.parse(url)
    query = uri.query |> then(&URI.decode_query(&1 || "")) |> Map.put("pageToken", token)
    %{uri | query: URI.encode_query(query)} |> URI.to_string()
  end

  defp parse_google_model_details(%{"models" => models}, api) when is_list(models) do
    details_from(models, &google_model_detail(&1, api))
    |> case do
      {:error, :empty_model_list} when models == [] -> {:ok, []}
      result -> result
    end
  end

  defp parse_google_model_details(_body, _api), do: {:error, :invalid_model_list}

  defp google_model_detail(%{"name" => name} = model, api) when is_binary(name) do
    case name do
      "models/" <> id ->
        if RequestTarget.valid_model?(id) do
          metadata =
            model
            |> normalize_metadata()
            |> Map.put("provenance", "google_models_api")
            |> Map.put("api_version", "v1beta")
            |> Map.put("provider_api_id", api.id)

          %ModelDetail{id: id, metadata: metadata}
        end

      _other ->
        nil
    end
  end

  defp google_model_detail(_model, _api), do: nil

  @spec google_next_page_token(map(), map()) ::
          {:ok, String.t() | nil} | {:error, atom()}
  defp google_next_page_token(body, seen) do
    case body["nextPageToken"] do
      nil ->
        {:ok, nil}

      "" ->
        {:ok, nil}

      token when is_binary(token) ->
        if Map.has_key?(seen, token),
          do: {:error, :repeated_page_token},
          else: {:ok, token}

      _ ->
        {:error, :invalid_page_token}
    end
  end

  defp http_options(url, headers, proxy) do
    [
      headers: headers,
      receive_timeout: @request_timeout_ms
    ]
    |> Keyword.merge(if(proxy, do: [], else: default_http_options(url)))
    |> Keyword.merge(Application.get_env(:backplane, :llm_model_discovery_http_options, []))
    |> then(fn opts -> if proxy, do: Keyword.put(opts, :proxy, proxy), else: opts end)
  end

  defp google_http_options(url, headers, proxy) do
    url
    |> http_options(headers, proxy)
    |> Keyword.put(:redirect, false)
    |> Keyword.put(:retry, false)
  end

  defp default_http_options(url) do
    case proxy_connect_options(url) do
      [] -> []
      connect_options -> [connect_options: connect_options]
    end
  end

  defp proxy_connect_options(url) do
    uri = URI.parse(url)

    if proxy_bypassed?(uri.host) do
      []
    else
      uri.scheme
      |> proxy_url_from_env()
      |> proxy_connect_options_from_url()
    end
  end

  defp proxy_url_from_env("https") do
    env("HTTPS_PROXY") || env("https_proxy") ||
      env("HTTP_PROXY") || env("http_proxy") ||
      env("ALL_PROXY") || env("all_proxy")
  end

  defp proxy_url_from_env("http") do
    env("HTTP_PROXY") || env("http_proxy") ||
      env("ALL_PROXY") || env("all_proxy")
  end

  defp proxy_url_from_env(_scheme), do: nil

  defp proxy_connect_options_from_url(nil), do: []

  defp proxy_connect_options_from_url(proxy_url) do
    uri = URI.parse(proxy_url)
    scheme = proxy_scheme(uri.scheme)

    cond do
      is_nil(scheme) or is_nil(uri.host) ->
        []

      is_binary(uri.userinfo) and uri.userinfo != "" ->
        [
          proxy: proxy_tuple(scheme, uri),
          proxy_headers: [{"proxy-authorization", "Basic " <> Base.encode64(uri.userinfo)}]
        ]

      true ->
        [proxy: proxy_tuple(scheme, uri)]
    end
  end

  defp proxy_tuple(scheme, uri) do
    options = [
      transport_opts: [timeout: @request_timeout_ms],
      tunnel_timeout: @request_timeout_ms
    ]

    {scheme, uri.host, uri.port || default_proxy_port(scheme), options}
  end

  defp proxy_scheme("http"), do: :http
  defp proxy_scheme("https"), do: :https
  defp proxy_scheme(_), do: nil

  defp default_proxy_port(:http), do: 80
  defp default_proxy_port(:https), do: 443

  defp proxy_bypassed?(nil), do: false

  defp proxy_bypassed?(host) do
    no_proxy = env("NO_PROXY") || env("no_proxy")
    no_proxy && no_proxy_match?(String.downcase(host), no_proxy)
  end

  defp no_proxy_match?(host, no_proxy) do
    no_proxy
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.any?(&no_proxy_entry_match?(host, String.downcase(&1)))
  end

  defp no_proxy_entry_match?(_host, "*"), do: true
  defp no_proxy_entry_match?(_host, ""), do: false

  defp no_proxy_entry_match?(host, "*." <> domain) do
    host == domain or String.ends_with?(host, "." <> domain)
  end

  defp no_proxy_entry_match?(host, "." <> domain) do
    host == domain or String.ends_with?(host, "." <> domain)
  end

  defp no_proxy_entry_match?(host, entry), do: host == entry

  defp env(name), do: System.get_env(name)

  @doc false
  def discovery_url(api) do
    path = api.model_discovery_path || default_discovery_path(api.api_surface)

    if String.starts_with?(path, ["http://", "https://"]) do
      path
    else
      String.trim_trailing(api.base_url, "/") <> "/" <> String.trim_leading(path, "/")
    end
  end

  defp default_discovery_path(:openai), do: "/models"
  defp default_discovery_path(:anthropic), do: "/v1/models"
  defp default_discovery_path(:google), do: "/models"
  defp default_discovery_path(:antigravity), do: "/v1internal:fetchAvailableModels"

  defp parse_model_details(%{"data" => models}) when is_list(models),
    do: if(models == [], do: {:error, :empty_model_list}, else: parse_model_details(models))

  defp parse_model_details(%{"models" => models}) when models == [],
    do: {:error, :empty_model_list}

  defp parse_model_details(%{"models" => models}) when is_list(models),
    do: parse_model_details(models)

  defp parse_model_details(models) when is_list(models),
    do: details_from(models, &model_detail/1)

  defp parse_model_details(_), do: {:error, :invalid_model_list}

  defp parse_codex_model_details(%{"models" => models}) when models == [],
    do: {:error, :empty_model_list}

  defp parse_codex_model_details(%{"data" => models}) when models == [],
    do: {:error, :empty_model_list}

  defp parse_codex_model_details(%{"models" => models}) when is_list(models),
    do: details_from(models, &codex_model_detail/1)

  defp parse_codex_model_details(_), do: {:error, :invalid_model_list}

  defp details_from(models, extractor) do
    models
    |> Enum.map(extractor)
    |> Enum.reduce_while({:ok, []}, fn
      %ModelDetail{} = detail, {:ok, details} ->
        {:cont, {:ok, [detail | details]}}

      nil, _details ->
        {:halt, {:error, :empty_model_list}}
    end)
    |> case do
      {:ok, details} -> {:ok, details |> Enum.reverse() |> Enum.uniq_by(& &1.id)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp model_detail(model) when is_map(model) do
    id = model_id(model)

    if blank?(id) do
      nil
    else
      %ModelDetail{id: id, metadata: normalize_metadata(model)}
    end
  end

  defp model_detail(model) when is_binary(model) do
    if blank?(model), do: nil, else: %ModelDetail{id: model, metadata: %{}}
  end

  defp model_detail(_model), do: nil

  defp codex_model_detail(%{"slug" => slug} = model) when is_binary(slug) do
    if blank?(slug) do
      nil
    else
      %ModelDetail{id: slug, metadata: normalize_metadata(model)}
    end
  end

  defp codex_model_detail(_model), do: nil

  defp model_id(%{"slug" => slug}) when is_binary(slug), do: slug
  defp model_id(%{"id" => id}) when is_binary(id), do: id
  defp model_id(%{"name" => name}) when is_binary(name), do: name
  defp model_id(_), do: nil

  defp normalize_metadata(model) when is_map(model),
    do: Map.new(model, fn {key, value} -> {to_string(key), value} end)

  defp persist_models(provider, api, model_details, generation) do
    Repo.transaction(fn ->
      lock_discovery_rows(provider, api)

      with :ok <- ensure_discovery_generation(generation) do
        result = do_persist_models(provider, api, model_details)

        case result do
          %{errors: []} -> result
          result -> Repo.rollback({:persistence_failed, result})
        end
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, result} ->
        result

      {:error, {:persistence_failed, result}} ->
        %{result | discovered: 0, created: 0, updated: 0}

      {:error, reason} ->
        add_error(empty_result(), format_error(reason))
    end
  end

  defp do_persist_models(provider, api, model_details) do
    model_details
    |> Enum.reduce_while(empty_result(), fn %ModelDetail{} = detail, result ->
      case persist_model_surface(provider, api, detail) do
        {:created, _model, _surface} ->
          {:cont, %{result | discovered: result.discovered + 1, created: result.created + 1}}

        {:updated, _model, _surface} ->
          {:cont, %{result | discovered: result.discovered + 1, updated: result.updated + 1}}

        {:error, reason} ->
          {:halt, add_error(result, "#{detail.id}: #{format_error(reason)}")}
      end
    end)
    |> maybe_finish_persistence(provider, api, model_details)
  end

  defp lock_discovery_rows(provider, api) do
    Provider |> where([row], row.id == ^provider.id) |> lock("FOR UPDATE") |> Repo.one()
    ProviderApi |> where([row], row.id == ^api.id) |> lock("FOR UPDATE") |> Repo.one()

    Credential
    |> where([row], row.name == ^provider.credential)
    |> lock("FOR UPDATE")
    |> Repo.one()

    model_ids =
      ProviderModel
      |> where([model], model.provider_id == ^provider.id)
      |> lock("FOR UPDATE")
      |> select([model], model.id)
      |> Repo.all()

    ProviderModelSurface
    |> where([surface], surface.provider_model_id in ^model_ids)
    |> lock("FOR UPDATE")
    |> Repo.all()

    :ok
  end

  defp maybe_finish_persistence(%{errors: []} = result, provider, api, details) do
    result
    |> maybe_prune_stale_models(provider, api, details)
    |> maybe_record_discovered_at(api)
  end

  defp maybe_finish_persistence(result, _provider, _api, _details), do: result

  defp persist_model_surface(provider, api, detail) do
    Repo.transaction(fn ->
      case upsert_model_surface(provider, api, detail) do
        {:error, reason} -> Repo.rollback(reason)
        result -> result
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp maybe_prune_stale_models(result, provider, api, model_ids) do
    remove_stale_model_surfaces(provider, api, model_ids)
    disable_orphan_discovered_models(provider)

    result
  end

  defp maybe_record_discovered_at(result, api) do
    case ProviderApi.update(api, %{last_discovered_at: DateTime.utc_now()}) do
      {:ok, updated_api} -> Map.put(result, :api_updated_at, updated_api.updated_at)
      {:error, reason} -> add_error(result, "last_discovered_at: #{format_error(reason)}")
    end
  end

  defp remove_stale_model_surfaces(provider, api, [] = _model_ids) do
    ProviderModelSurface
    |> join(:inner, [surface], model in ProviderModel, on: model.id == surface.provider_model_id)
    |> where(
      [surface, model],
      model.provider_id == ^provider.id and surface.provider_api_id == ^api.id and
        model.source == :discovered
    )
    |> Repo.delete_all()
  end

  defp remove_stale_model_surfaces(provider, api, model_details) do
    model_ids = Enum.map(model_details, & &1.id)

    ProviderModelSurface
    |> join(:inner, [surface], model in ProviderModel, on: model.id == surface.provider_model_id)
    |> where(
      [surface, model],
      model.provider_id == ^provider.id and surface.provider_api_id == ^api.id and
        model.source == :discovered and model.model not in ^model_ids
    )
    |> Repo.delete_all()
  end

  defp upsert_model_surface(provider, api, %ModelDetail{} = detail) do
    case ProviderModel.get_by_provider_and_model(provider.id, detail.id) do
      nil ->
        create_discovered_model(provider, api, detail)

      %ProviderModel{} = model ->
        upsert_surface(:updated, model, api, model_metadata(model, detail, api))
    end
  end

  defp create_discovered_model(provider, api, %ModelDetail{} = detail) do
    metadata = model_metadata(nil, detail, api)

    with {:ok, model} <-
           ProviderModel.create(%{
             provider_id: provider.id,
             model: detail.id,
             source: :discovered,
             enabled: true,
             display_name: detail.metadata["displayName"] || detail.id,
             metadata: metadata
           }),
         {:ok, surface} <- create_or_refresh_surface(model, api, metadata) do
      {:created, model, surface}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp upsert_surface(status, model, api, metadata) do
    attrs =
      if revive_discovered_model?(model) do
        %{enabled: true, metadata: metadata}
      else
        %{metadata: metadata}
      end

    with {:ok, model} <- ProviderModel.update(model, attrs) do
      case create_or_refresh_surface(model, api, metadata) do
        {:ok, surface} -> {status, model, surface}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp create_or_refresh_surface(model, api, metadata) do
    attrs = %{
      provider_model_id: model.id,
      provider_api_id: api.id,
      last_seen_at: DateTime.utc_now(),
      metadata: metadata
    }

    case ProviderModelSurface.get_by_model_and_api(model.id, api.id) do
      nil ->
        ProviderModelSurface.create(Map.put(attrs, :enabled, true))

      surface ->
        ProviderModelSurface.update(
          surface,
          Map.put(attrs, :metadata, Map.merge(surface.metadata || %{}, metadata))
        )
    end
  end

  defp disable_orphan_discovered_models(provider) do
    orphan_model_ids =
      ProviderModel
      |> join(:left, [model], surface in ProviderModelSurface,
        on: surface.provider_model_id == model.id
      )
      |> where([model], model.provider_id == ^provider.id and model.source == :discovered)
      |> group_by([model], model.id)
      |> having([_model, surface], count(surface.id) == 0)
      |> select([model], model.id)

    ProviderModel
    |> where([model], model.id in subquery(orphan_model_ids))
    |> Repo.update_all(set: [enabled: false])
  end

  defp model_metadata(nil, %ModelDetail{id: id, metadata: metadata}, api) do
    metadata
    |> Map.put("api_surface", Atom.to_string(api.api_surface))
    |> Map.put("slug", id)
  end

  defp model_metadata(model, %ModelDetail{metadata: metadata}, api) do
    upstream_metadata =
      metadata
      |> Map.put("api_surface", Atom.to_string(api.api_surface))
      |> Map.put("slug", model.model)

    (model.metadata || %{})
    |> Map.delete(@discovery_stale_key)
    |> Map.merge(upstream_metadata)
  end

  defp revive_discovered_model?(%ProviderModel{} = model) do
    model.source == :discovered and model.enabled == false and
      (model.surfaces == [] or (model.metadata || %{})[@discovery_stale_key] == true)
  end

  defp discovery_generation(provider_id, api_id) do
    provider = Provider.get(provider_id)
    api = ProviderApi.get(api_id)

    cond do
      is_nil(provider) or is_nil(api) or api.provider_id != provider_id ->
        {:error, :discovery_configuration_changed}

      not is_nil(provider.host_service_id) or not provider.enabled or
        not is_nil(provider.deleted_at) or not api.enabled or
          not api.model_discovery_enabled ->
        {:error, :discovery_disabled}

      true ->
        generation = %{
          provider_id: provider.id,
          provider_updated_at: provider.updated_at,
          credential: provider.credential,
          credential_updated_at: credential_updated_at(provider.credential),
          api_id: api.id,
          api_surface: api.api_surface,
          api_configuration: api_configuration(api),
          models: model_generation(provider.id),
          surfaces: surface_generation(provider.id)
        }

        {:ok, provider, api, generation}
    end
  end

  defp api_configuration(api) do
    Map.take(api, [
      :base_url,
      :default_headers,
      :backend_config,
      :enabled,
      :model_discovery_enabled,
      :model_discovery_path,
      :native_protocols
    ])
  end

  defp ensure_discovery_generation(generation) do
    case discovery_generation(generation.provider_id, generation.api_id) do
      {:ok, _provider, _api, ^generation} -> :ok
      _ -> {:error, :discovery_configuration_changed}
    end
  end

  defp credential_updated_at(name) do
    Credentials.list()
    |> Enum.find(&(&1.name == name))
    |> case do
      nil -> nil
      credential -> credential.updated_at
    end
  end

  defp model_generation(provider_id) do
    ProviderModel
    |> where([model], model.provider_id == ^provider_id)
    |> order_by([model], model.id)
    |> select([model], {model.id, model.updated_at, model.enabled, model.source})
    |> Repo.all()
  end

  defp surface_generation(provider_id) do
    ProviderModelSurface
    |> join(:inner, [surface], model in ProviderModel, on: surface.provider_model_id == model.id)
    |> where([_surface, model], model.provider_id == ^provider_id)
    |> order_by([surface, _model], surface.id)
    |> select(
      [surface, _model],
      {surface.id, surface.provider_model_id, surface.provider_api_id, surface.updated_at,
       surface.enabled}
    )
    |> Repo.all()
  end

  defp put_codex_client_version(url) do
    client_version = CodexVersion.current()

    uri = URI.parse(url)
    query = URI.decode_query(uri.query || "")

    if blank?(query["client_version"]) and not blank?(client_version) do
      %{uri | query: URI.encode_query(Map.put(query, "client_version", client_version))}
      |> URI.to_string()
    else
      url
    end
  end

  defp empty_result, do: %{discovered: 0, created: 0, updated: 0, errors: []}

  defp add_error(result, error), do: %{result | errors: result.errors ++ [error]}

  defp blank?(value), do: is_nil(value) or String.trim(to_string(value)) == ""

  defp format_error(%Ecto.Changeset{} = changeset), do: inspect(changeset.errors)
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)
end
