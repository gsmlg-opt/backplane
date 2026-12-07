defmodule Backplane.LLM.Images.Backend do
  @moduledoc """
  Resolves managed Images connections and prepares one bounded, non-replayable POST.
  Only the route snapshot is durable. The prepared request contains credentials and
  image bytes, and belongs exclusively to the executing worker.
  """

  import Ecto.Query, only: [from: 2]

  alias Backplane.{HTTPClient, OutboundProxies, Repo, Settings}
  alias Backplane.LLM.{CredentialPlug, HeaderPolicy, OpenAICodex, RateLimiter}
  alias Backplane.LLM.Images.{BackendProtocol, Operation, Store}
  alias Backplane.LLM.OpenAI.Service
  alias Backplane.Settings.Credentials
  alias Relayixir.Proxy.EnvironmentProxy

  @doc "Latest operation per service, restricted to non-sensitive fields for the operator UI."
  def last_operations([]), do: %{}

  def last_operations(service_ids) do
    query =
      from op in Operation,
        where: fragment("?->>'service_id'", op.route) in ^service_ids,
        distinct: fragment("?->>'service_id'", op.route),
        order_by: [desc: op.updated_at, desc: op.id],
        select:
          {fragment("?->>'service_id'", op.route),
           %{
             action: op.action,
             status: op.status,
             error_code: op.error_code,
             updated_at: op.updated_at,
             model: fragment("?->>'model'", op.route),
             backend: fragment("?->>'backend'", op.route)
           }}

    query |> Repo.all() |> Map.new()
  end

  def available?(action), do: Service.image_routes(operation(action)) != []

  def available?(action, models) do
    routes = Service.image_routes(operation(action))

    Enum.any?(models, fn model ->
      case String.split(model, "/", parts: 2) do
        [name, raw] ->
          Enum.any?(routes, &(&1.provider.name == name and allowed?(&1.service, raw)))

        [raw] ->
          Enum.any?(routes, &allowed?(&1.service, raw))
      end
    end)
  end

  def resolve(action, args) do
    routes = Service.image_routes(operation(action))

    with {:ok, route, model} <- select(routes, action, args["model"]),
         :ok <- BackendProtocol.validate(route.backend, model, action, args),
         :ok <- edit_enabled(route, args) do
      {:ok, snapshot(route, model)}
    end
  end

  def prepare(snapshot, action, args, inputs) do
    with {:ok, output_limit} <- output_limit(),
         {:ok, route} <- active_route(snapshot, action, args),
         {:ok, path, body} <- BackendProtocol.body(route, snapshot["model"], args, inputs),
         {:ok, headers} <- headers(route),
         # OAuth refresh can take a network round trip. Recheck the route and
         # use current proxy and size policies before the worker marks it sent.
         {:ok, current} <- active_route(snapshot, action, args),
         :ok <- request_fits(body, current.service.max_request_bytes),
         {:ok, url} <- url(current, path),
         {:ok, connect} <- connect_options(current.provider, url),
         :ok <- rate_limit(current.provider) do
      service = current.service

      http = [
        url: url,
        headers: HeaderPolicy.merge_ordered([headers, [{"content-type", "application/json"}]]),
        body: body,
        connect_options: connect,
        receive_timeout: min(snapshot["request_timeout_ms"], service.request_timeout_ms),
        max_body_bytes: min(service.max_response_bytes, 4 * div(output_limit + 2, 3) + 1_048_576),
        redirect: false,
        retry: false,
        max_retries: 0,
        http2_unprocessed_retry: false,
        http1_reuse: false,
        decode_body: false
      ]

      {:ok, %{http: http, output_limit: output_limit, format: args["output_format"]}}
    end
  end

  defp active_route(snapshot, action, args) do
    routes = Service.image_routes(operation(action))
    model = snapshot["model"]

    with %{service: service} = route <-
           Enum.find(routes, &(&1.service.id == snapshot["service_id"])),
         true <- allowed?(service, model) and same_connection?(route, snapshot),
         :ok <- BackendProtocol.validate(route.backend, model, action, args),
         :ok <- edit_enabled(route, args) do
      {:ok, route}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :model_unavailable}
    end
  end

  defp output_limit do
    case Store.output_limit() do
      0 -> {:error, :image_service_unconfigured}
      limit -> {:ok, limit}
    end
  end

  defp request_fits(body, limit) when byte_size(body) <= limit, do: :ok
  defp request_fits(_, _), do: {:error, :payload_too_large}

  def execute(%{http: http, output_limit: limit, format: format}) do
    case HTTPClient.post(http) do
      {:ok, response} ->
        BackendProtocol.result(response, min(limit, Store.output_limit()), format)

      {:error, %{reason: :response_too_large}} ->
        {:error, :payload_too_large, :may_have_been_sent, nil}

      {:error, %{reason: :timeout}} ->
        {:error, :execution_timeout, :may_have_been_sent, nil}

      {:error, _} ->
        {:error, :unknown_outcome, :may_have_been_sent, nil}
    end
  end

  defp select(routes, action, nil) do
    id = Settings.get("image.default_#{action}_service")

    case Enum.find(routes, &(&1.service.id == id)) do
      %{service: %{default_model: model}} = route when is_binary(model) -> {:ok, route, model}
      _ -> {:error, :image_service_unconfigured}
    end
  end

  defp select(routes, _action, model) when is_binary(model) do
    {provider, raw} =
      case String.split(model, "/", parts: 2) do
        [name, raw] -> {name, raw}
        [raw] -> {nil, raw}
      end

    matches =
      Enum.filter(routes, fn route ->
        (is_nil(provider) or provider == route.provider.name) and allowed?(route.service, raw)
      end)

    case matches do
      [route] -> {:ok, route, raw}
      [] -> {:error, :model_unavailable}
      _ -> {:error, :ambiguous_model}
    end
  end

  defp select(_routes, _action, _model), do: {:error, :invalid_arguments}

  defp allowed?(service, model) do
    is_binary(model) and model != "" and
      (service.model_policy == :passthrough or model in service.models)
  end

  defp edit_enabled(%{service: %{image_edit_enabled: false}}, %{"reference_images" => [_ | _]}),
    do: {:error, :capability_unsupported}

  defp edit_enabled(_, _), do: :ok

  defp operation(action) when action in [:edit, "edit"], do: :image_edit
  defp operation(action) when action in [:generate, "generate"], do: :image_generation

  defp snapshot(route, model) do
    %{
      "service_id" => route.service.id,
      "provider_id" => route.provider.id,
      "provider" => route.provider.name,
      "model" => model,
      "backend" => route.backend,
      "request_timeout_ms" => route.service.request_timeout_ms,
      "service_revision" => DateTime.to_iso8601(route.service.updated_at),
      "connection_revision" => connection_revision(route)
    }
  end

  defp connection_revision(route) do
    # Endpoint or account changes after admission must never silently redirect paid work.
    credential = Backplane.Settings.Credentials.Vault.get(route.provider.credential)
    identity = credential && {credential.id, (credential.metadata || %{})["account_id"]}

    connection =
      {route.api.id, route.api.base_url, route.provider.id, route.provider.credential, identity,
       route.provider.default_headers, route.api.default_headers}

    :crypto.hash(:sha256, :erlang.term_to_binary(connection, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  defp same_connection?(route, admitted) do
    route.backend == admitted["backend"] and route.provider.name == admitted["provider"] and
      connection_revision(route) == admitted["connection_revision"]
  end

  defp url(%{backend: "codex", api: api}, path) do
    with {:ok, base} <- OpenAICodex.validate_backend_base_url(api.base_url) do
      {:ok, String.trim_trailing(base, "/") <> "/" <> path}
    end
  end

  defp url(route, path), do: {:ok, Service.url(route, path)}

  defp headers(%{backend: "codex"} = route) do
    case Credentials.fetch_with_meta(route.provider.credential) do
      {:ok, token, %{auth_type: "openai_oauth"} = meta} ->
        {replace, defaults} =
          CredentialPlug.codex_headers(
            token,
            meta,
            route.provider.default_headers,
            route.api.default_headers
          )

        {:ok, HeaderPolicy.merge_ordered([defaults, replace])}

      _ ->
        {:error, :credential_unavailable}
    end
  end

  defp headers(route), do: Service.auth_headers(route)

  defp rate_limit(provider) do
    case RateLimiter.check(provider.id, provider.rpm_limit) do
      :ok -> :ok
      _ -> {:error, :rate_limited}
    end
  end

  defp connect_options(provider, url) do
    case OutboundProxies.relay(provider) do
      :environment ->
        uri = URI.parse(url)
        scheme = if uri.scheme == "https", do: :https, else: :http
        {:ok, EnvironmentProxy.connect_options(scheme, uri.host, uri.port)}

      {:error, _} ->
        {:error, :outbound_proxy_unavailable}

      proxy ->
        {:ok, [proxy: proxy]}
    end
  end
end
