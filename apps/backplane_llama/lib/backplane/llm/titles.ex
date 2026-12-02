defmodule Backplane.LLM.Titles do
  @moduledoc "Independent session title generation through an operator-owned policy."

  alias Backplane.Endpoints
  alias Backplane.LLM.AccessEvent
  alias Backplane.LLM.Titles.{Config, Executor, Observation, Policy}
  alias Backplane.Observability.Context

  @doc "Generates a title for a caller that only needs the result."
  def generate(conn, params) do
    # Only the HTTP entry point can return bytes buffered by a socket probe.
    {result, _conn} = generate(conn, params, Observation.safe_conn(conn))
    result
  end

  @doc "Generates a title and returns the connection updated by downstream polling."
  def generate_with_conn(conn, params), do: generate(conn, params, conn)

  defp generate(conn, params, downstream) do
    access = access(conn)

    case Config.get() do
      {:ok, config} ->
        generate_configured(conn, params, config, access, downstream)

      {:error, _} ->
        error = Policy.error(503, "unconfigured", "The title service is unconfigured")

        {reject_with_access(access, conn, error, metadata(conn, generation_id(params), nil)),
         conn}
    end
  end

  def reject(conn, error),
    do: reject_with_access(access(conn), conn, error, metadata(conn, nil, nil))

  defp generate_configured(conn, params, config, access, downstream) do
    access = %{
      AccessEvent.put_requested_model(access, config.model)
      | api_surface: to_string(config.protocol)
    }

    metadata = metadata(conn, generation_id(params), config.policy_version)

    with :ok <- enabled(config),
         {:ok, request} <- Policy.validate_request(params, config),
         :ok <- authorize_model(conn, config) do
      Executor.run(access, downstream, config, request, metadata)
    else
      {:error, error} -> {reject_with_access(access, conn, error, metadata), conn}
    end
  end

  defp enabled(%{enabled: true}), do: :ok
  defp enabled(_), do: {:error, Policy.error(503, "disabled", "The title service is disabled")}

  defp authorize_model(conn, config) do
    case conn.private[:backplane_endpoint] do
      nil ->
        :ok

      endpoint ->
        if Endpoints.model_allowed?(endpoint, config.model),
          do: :ok,
          else: {:error, Policy.error(403, "model_forbidden", "The title model is not allowed")}
    end
  end

  defp reject_with_access(access, conn, error, metadata) do
    result = {:error, error}

    Observation.finalize(
      access,
      Observation.safe_conn(conn),
      result,
      Observation.usage(nil, %{}, metadata)
    )

    result
  end

  defp access(conn) do
    request_id =
      List.first(Plug.Conn.get_resp_header(conn, "x-request-id")) ||
        conn.assigns[:request_id] ||
        List.first(Plug.Conn.get_req_header(conn, "x-request-id"))

    context = Context.get(conn) || Context.root()
    context = if request_id, do: %{context | request_id: request_id}, else: context
    conn = Context.put(conn, context)

    %{
      AccessEvent.start(conn, "titles.generate", :titles)
      | attempt_count: 0,
        request_bytes: nil,
        path: conn.private[:backplane_title_path] || conn.request_path
    }
  end

  defp metadata(conn, generation_id, policy_version) do
    endpoint = conn.private[:backplane_endpoint]

    %{
      generation_id: generation_id,
      policy_version: policy_version,
      endpoint_id: endpoint && endpoint.id
    }
  end

  defp generation_id(%{"generation_id" => value}) when is_binary(value) do
    if match?({:ok, _}, Ecto.UUID.cast(value)), do: value
  end

  defp generation_id(_), do: nil
end
