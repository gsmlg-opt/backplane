defmodule Backplane.LLM.Router do
  @moduledoc """
  Plug.Router that handles LLM proxy requests.

  Aggregates LLM providers behind a single OpenAI/Anthropic-compatible endpoint.
  Routes:
  - GET  /v1                           — protected-resource descriptor
  - GET  /v1/models                    — aggregated model listing
  - GET  /v1/model-catalog/:client      — Codex, Sigma or Synapsis model discovery
  - GET  /v1/codex/models               — compatible Codex catalog path
  - GET  /v1/realtime/models            — configured Realtime model listing
  - GET / POST /v1/live/sessions        — OpenAI Live WebSocket / WebRTC session creation
  - POST /v1/messages                  — Anthropic Messages API
  - POST /v1/embeddings                — OpenAI-compatible Embeddings API
  - POST /v1/chat/completions          — OpenAI Chat Completions API
  - POST /v1/responses                 — OpenAI Responses API
  - GET /v1/responses                  — native WebSocket entry (first-create model routing)
  - GET /v1/responses/:id              — opt-in owned retrieval / stream resume
  - POST /v1/responses/:id/cancel      — opt-in owned background cancellation
  - DELETE /v1/responses/:id           — opt-in owned deletion
  - POST _                             — supported repeated-prefix compatibility routes
  """

  use Plug.Router

  require Logger

  import Plug.Conn

  alias Backplane.LLM.{
    AccessEvent,
    ClientCatalog,
    CredentialPlug,
    CodexCatalog,
    ModelExtractor,
    ModelResolver,
    Provider,
    ProviderApi,
    ProtocolRoute,
    RateLimiter
  }

  alias Backplane.Embedding
  alias Backplane.Endpoints
  alias Backplane.Endpoints.Endpoint
  alias Backplane.LLM.MemoryStream
  alias Backplane.LLM.ModelCatalog

  alias Backplane.Audio.{
    AccessLifecycle,
    Downstream,
    Error,
    Request,
    Resolver,
    Speech,
    Transcription,
    Voices
  }

  alias Backplane.Audio.Media.Session
  alias Relayixir.Proxy.{HttpPlug, Upstream}

  plug(Backplane.Transport.CORS)
  plug(:match)

  plug(Backplane.Auth.ResourceAuthPlug,
    resource: :v1,
    required_scope: {Backplane.LLM.ResourceAuthorization, :required_scope, []}
  )

  plug(Backplane.LLM.ResourceAuthorization)

  plug(Backplane.LLM.OpenAI.Dispatch)

  plug(:parse_request)

  plug(:dispatch)

  # Parsing runs after authentication but before the routed access lifecycle.
  # Keep these failures in the same log without duplicating successful requests
  # or the separate audio lifecycle.
  # credo:disable-for-next-line Credo.Check.Design.TagTODO
  # TODO(upstream): gsmlg-dev/gaoxy#28 - observe HTTP failures before Plug once available.
  defp parse_request(conn, opts) do
    protocol =
      if conn.request_path == "/v1/embeddings",
        do: :openai,
        else: ProtocolRoute.client_protocol(conn.request_path)

    if protocol == :unknown do
      Backplane.Audio.RouteParser.call(conn, opts)
    else
      access = AccessEvent.start(conn, operation_for_path(conn.request_path), protocol)

      AccessEvent.with_failure_logging(access, conn, fn ->
        parse_conversation(conn, opts, access)
      end)
    end
  end

  defp parse_conversation(conn, opts, access) do
    Backplane.Audio.RouteParser.call(conn, opts)
  rescue
    error in [Plug.Parsers.ParseError, Plug.Parsers.RequestTooLargeError] ->
      {status, code, message} =
        case error do
          %Plug.Parsers.ParseError{} ->
            {400, "invalid_json", "Malformed request body"}

          %Plug.Parsers.RequestTooLargeError{} ->
            {413, "request_too_large", "Request body too large"}
        end

      result =
        conn
        |> send_json(status, %{
          "error" => %{
            "message" => message,
            "type" => "invalid_request_error",
            "code" => code
          }
        })
        |> halt()

      AccessEvent.finalize(access, result, :error,
        error_kind: :validation,
        error_code: code,
        error_reason: code
      )

      result
  end

  # ── Routes ────────────────────────────────────────────────────────────────────

  get "/v1" do
    resource = resource_key(conn)

    send_json(conn, 200, %{
      "resource" => Backplane.Auth.Resources.uri(resource),
      "resource_documentation" => Backplane.Auth.Resources.documentation_uri(resource)
    })
  end

  get "/v1/models" do
    entries =
      case conn.private[:backplane_endpoint] do
        %Endpoint{models: models} -> Enum.filter(ModelCatalog.entries(), &(&1["id"] in models))
        _ -> ModelCatalog.entries()
      end

    send_json(conn, 200, %{"object" => "list", "data" => entries})
  end

  get "/v1/codex/models" do
    send_codex_catalog(conn)
  end

  get "/v1/model-catalog/codex" do
    send_codex_catalog(conn)
  end

  get "/v1/model-catalog/sigma" do
    send_client_catalog(conn, :sigma)
  end

  get "/v1/model-catalog/synapsis" do
    send_client_catalog(conn, :synapsis)
  end

  get "/v1/realtime/models" do
    send_json(conn, 200, %{
      "object" => "list",
      "data" => Backplane.LLM.OpenAI.Service.realtime_models()
    })
  end

  post "/v1/messages" do
    proxy_request(conn, :anthropic_messages)
  end

  post "/v1/embeddings" do
    proxy_embedding_request(conn)
  end

  get "/v1/audio/voices" do
    conn = fetch_query_params(conn)

    case Voices.list(conn.query_params["model"]) do
      {:ok, voices} -> send_json(conn, 200, %{object: "list", data: voices})
      {:error, %Error{} = error} -> Error.send(conn, error)
    end
  end

  post "/v1/audio/speech" do
    audio_contract(conn, :speech)
  end

  post "/v1/audio/transcriptions" do
    audio_contract(conn, :transcription)
  end

  post "/v1/chat/completions" do
    proxy_request(conn, :openai_chat_completions)
  end

  post "/v1/responses" do
    proxy_request(conn, :openai_responses)
  end

  get "/v1/responses" do
    Backplane.LLM.ResponsesWebSocket.call(conn)
  end

  get "/v1/realtime" do
    Backplane.LLM.OpenAI.RealtimeWebSocket.call(conn)
  end

  get "/v1/live/sessions" do
    Backplane.LLM.OpenAI.LiveWebSocket.call(conn)
  end

  get "/v1/responses/:response_id" do
    Backplane.LLM.ResponsesLifecycle.call(conn, response_id, :retrieve)
  end

  post "/v1/responses/:response_id/cancel" do
    Backplane.LLM.ResponsesLifecycle.call(conn, response_id, :cancel)
  end

  delete "/v1/responses/:response_id" do
    Backplane.LLM.ResponsesLifecycle.call(conn, response_id, :delete)
  end

  post _ do
    case ProtocolRoute.client_protocol(conn.request_path) do
      :unknown ->
        send_json(conn, 404, %{
          "error" => %{
            "message" => "Unsupported LLM API route",
            "type" => "invalid_request_error",
            "code" => "unsupported_api_route"
          }
        })

      client_protocol ->
        proxy_request(conn, client_protocol)
    end
  end

  match _ do
    send_json(conn, 404, %{
      "type" => "error",
      "error" => %{"type" => "not_found_error", "message" => "Route not found"}
    })
  end

  # ── Proxy dispatch ────────────────────────────────────────────────────────────

  defp send_codex_catalog(conn) do
    {catalog, _invalid} = CodexCatalog.response()
    send_json(conn, 200, catalog)
  end

  defp send_client_catalog(conn, client) do
    conn = fetch_query_params(conn)
    requested = Map.get(conn.query_params, "protocol", "openai_responses")

    case Enum.find(ClientCatalog.protocols(client), &(to_string(&1) == requested)) do
      nil ->
        send_json(conn, 400, %{
          "error" => %{
            "type" => "invalid_request_error",
            "code" => "invalid_parameter",
            "param" => "protocol",
            "message" => "Unsupported protocol for this model catalog"
          }
        })

      protocol ->
        {catalog, _invalid} = CodexCatalog.response(client, protocol)
        send_json(conn, 200, catalog)
    end
  end

  defp audio_contract(conn, operation) do
    validator = if operation == :speech, do: &Request.speech/1, else: &Request.transcription/1

    session_result =
      case {conn.private[:audio_session], conn.private[:audio_observer]} do
        {session, observer} when is_pid(session) and is_pid(observer) -> {:ok, session}
        _ -> {:error, Error.new(503, "Audio admission unavailable", nil, "audio_unavailable")}
      end

    case session_result do
      {:ok, session} ->
        try do
          with {:ok, request} <- validator.(conn.body_params),
               request = Map.put(request, :observer, conn.private.audio_observer),
               _ <- AccessLifecycle.update(request.observer, %{requested_model: request.model}),
               {:ok, resolution} <- Resolver.resolve(operation, request.model),
               :ok <- Resolver.validate_request(resolution, request),
               true <- resolution.binding.native_protocol == :minimax do
            deadline = conn.private.audio_deadline
            execute_audio(conn, operation, request, resolution, session, deadline)
          else
            false ->
              audio_error(
                conn,
                Error.new(
                  422,
                  "Unsupported audio provider",
                  "model",
                  "audio_provider_unsupported"
                )
              )

            {:error, %Error{} = error} ->
              audio_error(conn, error)
          end
        rescue
          error ->
            AccessLifecycle.finish(
              conn.private[:audio_observer],
              :error,
              nil,
              "audio_request_failed"
            )

            reraise error, __STACKTRACE__
        catch
          kind, reason ->
            AccessLifecycle.finish(
              conn.private[:audio_observer],
              :error,
              nil,
              "audio_request_failed"
            )

            :erlang.raise(kind, reason, __STACKTRACE__)
        after
          safe_release_audio_session(session)

          case conn.body_params do
            %{"file" => %Plug.Upload{} = upload} -> Plug.Upload.delete(upload)
            _ -> :ok
          end
        end

      {:error, %Error{} = error} ->
        audio_error(conn, error)
    end
  end

  defp execute_audio(conn, :speech, request, resolution, session, deadline) do
    owner = self()

    task =
      owned_audio_task(fn ->
        owner_ref = Process.monitor(owner)

        consumer = fn event, acc ->
          ref = make_ref()
          send(owner, {:audio_event, self(), ref, event})

          receive do
            {:audio_ack, ^ref, :ok} ->
              {:ok, acc}

            {:audio_ack, ^ref, {:error, error}} ->
              {:error, error, acc}

            {:DOWN, ^owner_ref, :process, ^owner, _} ->
              {:error, Error.new(499, "Client disconnected", nil, "audio_cancelled"), acc}
          after
            max(deadline - System.monotonic_time(:millisecond), 0) ->
              {:error, audio_timeout(), acc}
          end
        end

        Speech.run(request, resolution, session, deadline, consumer, nil)
      end)

    consumer = fn
      {:chunk, bytes}, conn -> audio_chunk(conn, bytes, "audio/mpeg")
      {:file, artifact}, conn -> audio_file(conn, artifact)
    end

    case await_audio_task(task, conn, deadline, consumer) do
      {:ok, {:ok, _, _metadata}, conn} ->
        AccessLifecycle.finish(conn.private.audio_observer, :success, 200)
        conn

      {:ok, {:error, %Error{} = error, _, _metadata}, conn} ->
        if conn.state in [:chunked, :file] do
          AccessLifecycle.finish_error(conn.private.audio_observer, error, conn.status)
          Downstream.abort(conn)

          raise Plug.Conn.NotSentError,
            message: "Audio stream failed after response commitment: #{error.code}"
        else
          audio_error(conn, error)
        end

      {:error, %Error{} = error, conn} ->
        if conn.state in [:chunked, :file] do
          AccessLifecycle.finish_error(conn.private.audio_observer, error, conn.status)
          Downstream.abort(conn)
          raise Plug.Conn.NotSentError, message: "Audio stream interrupted: #{error.code}"
        else
          audio_error(conn, error)
        end
    end
  end

  defp execute_audio(conn, :transcription, request, resolution, session, deadline) do
    task =
      owned_audio_task(fn ->
        Transcription.run(request, resolution, session, deadline)
      end)

    case await_audio_task(task, conn, deadline, fn _, conn -> {:ok, conn} end) do
      {:ok, {:ok, text, _metadata}, conn} ->
        body =
          if request.response_format == "text",
            do: text,
            else: Formata.JSON.encode!(%{"text" => text})

        mime = if request.response_format == "text", do: "text/plain", else: "application/json"

        sent =
          deliver_audio_response(conn, deadline, byte_size(body), fn ->
            conn |> put_resp_content_type(mime, "utf-8") |> send_resp(200, body)
          end)

        AccessLifecycle.finish(conn.private.audio_observer, :success, 200)
        sent

      {:ok, {:error, %Error{} = error, _metadata}, conn} ->
        audio_error(conn, error)

      {:error, %Error{} = error, conn} ->
        audio_error(conn, error)
    end
  end

  defp deliver_audio_response(conn, deadline, bytes, fun) do
    case Downstream.start(conn, deadline) do
      {:ok, downstream} ->
        try do
          delivered = Downstream.deliver(downstream, deadline, fun)
          AccessLifecycle.delivered(conn.private.audio_observer, bytes)

          case Downstream.restore(delivered, downstream) do
            {:ok, restored} ->
              restored

            {:error, _} ->
              audio_disconnected(conn)
              raise Plug.Conn.NotSentError, message: "Audio client disconnected"
          end
        after
          Downstream.stop(downstream)
        end

      {:error, _} ->
        audio_disconnected(conn)
        raise Plug.Conn.NotSentError, message: "Audio client disconnected"
    end
  end

  defp owned_audio_task(fun) do
    owner = self()
    task = Task.Supervisor.async_nolink(Backplane.Audio.Media.TaskSupervisor, fun)

    spawn(fn ->
      owner_ref = Process.monitor(owner)
      task_ref = Process.monitor(task.pid)

      receive do
        {:DOWN, ^owner_ref, :process, ^owner, _} -> Process.exit(task.pid, :kill)
        {:DOWN, ^task_ref, :process, _, _} -> :ok
      end
    end)

    task
  end

  defp await_audio_task(task, conn, deadline, consumer) do
    case Downstream.start(conn, deadline) do
      {:ok, downstream} ->
        try do
          result = await_audio_loop(task, conn, deadline, consumer, downstream)
          result_conn = elem(result, tuple_size(result) - 1)

          case Downstream.restore(result_conn, downstream) do
            {:ok, restored} ->
              put_elem(result, tuple_size(result) - 1, restored)

            {:error, error} ->
              AccessLifecycle.finish_error(conn.private.audio_observer, error, result_conn.status)
              raise Plug.Conn.NotSentError, message: error.message
          end
        after
          Downstream.stop(downstream)
          if Process.alive?(task.pid), do: Task.shutdown(task, :brutal_kill)
        end

      {:error, error} ->
        Task.shutdown(task, :brutal_kill)
        {:error, error, conn}
    end
  end

  defp await_audio_loop(task, conn, deadline, consumer, downstream) do
    case Downstream.poll(conn, downstream) do
      {:ok, next_conn} ->
        await_audio_receive(task, next_conn, deadline, consumer, downstream)

      {:error, %Error{code: "audio_timeout"} = error, next_conn} ->
        Task.shutdown(task, :brutal_kill)
        {:error, error, next_conn}

      # The client read the whole response and closed; stop polling the closed
      # connection and wait for the worker's own result.
      {:error, %Error{code: "audio_cancelled"}, next_conn} when conn.state in [:sent, :file] ->
        await_audio_receive(task, next_conn, deadline, consumer, nil)

      {:error, error, next_conn} ->
        Task.shutdown(task, :brutal_kill)
        AccessLifecycle.finish_error(next_conn.private.audio_observer, error, next_conn.status)
        Downstream.abort(next_conn)
        raise Plug.Conn.NotSentError, message: error.message
    end
  end

  defp await_audio_receive(%Task{ref: task_ref} = task, conn, deadline, consumer, downstream) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    if timeout == 0 do
      Task.shutdown(task, :brutal_kill)
      {:error, audio_timeout(), conn}
    else
      receive do
        {:audio_event, pid, ref, event} when pid == task.pid ->
          case Downstream.deliver(downstream, deadline, fn -> consumer.(event, conn) end) do
            {:ok, next_conn} ->
              bytes =
                case event do
                  {:chunk, bytes} -> byte_size(bytes)
                  {:file, artifact} -> artifact.bytes
                end

              AccessLifecycle.delivered(conn.private.audio_observer, bytes)
              send(pid, {:audio_ack, ref, :ok})
              await_audio_loop(task, next_conn, deadline, consumer, downstream)

            {:error, %Error{} = error, next_conn} ->
              send(pid, {:audio_ack, ref, {:error, error}})
              await_audio_loop(task, next_conn, deadline, consumer, downstream)
          end

        {^task_ref, result} ->
          Task.ignore(task)
          {:ok, result, conn}

        {:DOWN, ^task_ref, :process, _pid, _reason} ->
          {:error, Error.new(503, "Audio worker failed", nil, "audio_unavailable"), conn}
      after
        min(timeout, 50) ->
          await_audio_loop(task, conn, deadline, consumer, downstream)
      end
    end
  end

  defp audio_timeout,
    do: Error.new(504, "Audio request timed out", nil, "audio_timeout", "api_error")

  defp audio_file(conn, %{path: path, mime: mime, plan: %{target: %{extension: extension}}}) do
    if File.regular?(path) do
      conn =
        conn
        |> put_resp_content_type(mime, nil)
        |> put_resp_header("cache-control", "no-transform")
        |> put_resp_header("content-disposition", "attachment; filename=\"speech.#{extension}\"")
        |> send_file(200, path)

      {:ok, conn}
    else
      {:error, Error.new(503, "Audio output unavailable", nil, "audio_output_unavailable"), conn}
    end
  end

  defp audio_chunk(conn, bytes, mime) do
    conn =
      if conn.state == :unset,
        do:
          conn
          |> put_resp_content_type(mime, nil)
          |> put_resp_header("cache-control", "no-transform")
          |> send_chunked(200),
        else: conn

    case chunk(conn, bytes) do
      {:ok, conn} -> {:ok, conn}
      {:error, _} -> {:error, Error.new(499, "Client disconnected", nil, "audio_cancelled"), conn}
    end
  end

  defp safe_release_audio_session(session) do
    Session.release(session)
  catch
    :exit, _ -> :ok
  end

  defp audio_error(conn, error) do
    sent = Error.send(conn, error)
    AccessLifecycle.finish_error(conn.private[:audio_observer], error)
    sent
  end

  defp audio_disconnected(conn) do
    AccessLifecycle.finish(
      conn.private[:audio_observer],
      :cancelled,
      conn.status,
      "audio_cancelled"
    )
  end

  defp strip_repeated_request_prefix(%Plug.Conn{} = conn, prefix) do
    stripped = Enum.drop_while(conn.path_info, &(&1 == prefix))

    if stripped == conn.path_info do
      conn
    else
      put_request_path(conn, stripped)
    end
  end

  defp put_request_path(conn, path_info) do
    conn
    |> Map.put(:path_info, path_info)
    |> Map.put(:request_path, "/" <> Enum.join(path_info, "/"))
  end

  @doc "In-process Memory calls only. Public requests always enter through the authenticated router."
  def memory_request(operation, params, headers, on_chunk \\ nil)
      when operation in [:responses, :messages, :embedding] do
    path = if operation == :embedding, do: "/v1/embeddings", else: "/v1/#{operation}"
    body = Formata.JSON.encode!(params)

    conn =
      Plug.Test.conn(:post, path, body)
      |> put_private(:backplane_internal, true)
      |> put_req_header("content-type", "application/json")
      |> assign(:raw_body, body)

    conn =
      Enum.reduce(headers, conn, fn {key, value}, conn -> put_req_header(conn, key, value) end)

    conn = if on_chunk, do: MemoryStream.attach(conn, on_chunk), else: conn

    result =
      case operation do
        :embedding -> proxy_embedding_request(conn)
        _ -> proxy_request(conn, ProtocolRoute.client_protocol(path))
      end

    case Formata.JSON.decode(result.resp_body) do
      {:ok, json} -> %{status: result.status, body: json}
      {:error, _} -> %{status: result.status, body: result.resp_body}
    end
  end

  defp proxy_request(conn, client_protocol) do
    api_type = api_type(client_protocol)
    access = AccessEvent.start(conn, operation_for_path(conn.request_path), client_protocol)
    raw_body = conn.assigns[:raw_body] || ""

    case ModelExtractor.extract(raw_body) do
      {:error, reason} ->
        conn = send_model_error(conn, api_type, reason)

        finalize_access(access, conn, :error,
          error_kind: :validation,
          error_code: error_code_for_model_error(reason),
          error_reason: reason
        )

        conn

      {:ok, model_string} ->
        access = AccessEvent.put_requested_model(access, model_string)

        with :ok <- check_endpoint_model(conn, model_string),
             {:ok, provider, raw_model} <- ModelResolver.resolve(api_type, model_string),
             {:ok, provider_api} <- fetch_provider_api(provider, api_type),
             :ok <- reject_codex_chat_completions(conn, provider),
             {:ok, :native} <- ProtocolRoute.select(client_protocol, provider_api),
             :ok <- check_rate_limit(provider),
             {:ok, rewritten_body} <-
               ModelExtractor.replace_model(raw_body, model_string, raw_model),
             {:ok, auth_headers} <-
               proxy_auth_headers(provider, provider_api, client_protocol, api_type) do
          if provider.host_service_id do
            do_host_proxy(
              conn,
              provider,
              provider_api,
              client_protocol,
              {model_string, raw_model},
              rewritten_body,
              auth_headers,
              access
            )
          else
            conn = upstream_request_conn(conn, api_type, provider_api)
            upstream = build_upstream(provider, provider_api, auth_headers)

            do_proxy(
              conn,
              upstream,
              provider,
              {model_string, raw_model},
              rewritten_body,
              client_protocol,
              access,
              provider_api
            )
          end
        else
          {:error, :model_not_allowed} ->
            reject_model_not_allowed(conn, api_type, access)

          {:error, :no_provider} ->
            conn = send_not_found(conn, api_type, model_string)

            finalize_access(access, conn, :error,
              error_kind: :routing,
              error_code: "model_not_found",
              error_reason: :no_provider
            )

            conn

          {:error, :codex_requires_responses_api} ->
            conn = send_codex_rejection(conn)

            finalize_access(access, conn, :error,
              error_kind: :validation,
              error_code: "codex_requires_responses_api",
              error_reason: :codex_requires_responses_api
            )

            conn

          {:error, {:unsupported_translation, requested_protocol, native_protocols}} ->
            conn =
              send_unsupported_translation(
                conn,
                api_type,
                requested_protocol,
                native_protocols
              )

            finalize_access(access, conn, :error,
              error_kind: :routing,
              error_code: "unsupported_protocol_translation",
              error_reason: :unsupported_protocol_translation
            )

            conn

          {:error, :api_type_mismatch, provider} ->
            conn = send_api_type_mismatch(conn, client_protocol, model_string, provider)

            finalize_access(access, conn, :error,
              error_kind: :routing,
              error_code: "api_type_mismatch",
              error_reason: :api_type_mismatch,
              provider: provider
            )

            conn

          {:error, :rate_limited, retry_after, provider} ->
            conn = send_rate_limit_error(conn, api_type, retry_after)

            finalize_access(access, conn, :error,
              error_kind: :rate_limit,
              error_code: "rate_limit_exceeded",
              error_reason: "rate_limited",
              provider: provider
            )

            conn

          {:error, :invalid_json} ->
            conn = send_model_error(conn, api_type, :invalid_json)

            finalize_access(access, conn, :error,
              error_kind: :validation,
              error_code: "invalid_json",
              error_reason: :invalid_json
            )

            conn

          {:error, _} ->
            conn = send_error(conn, api_type, 503, "Provider credential not configured")

            finalize_access(access, conn, :error,
              error_kind: :auth,
              error_code: "credential_missing",
              error_reason: "credential_missing"
            )

            conn
        end
    end
  end

  defp resource_key(conn) do
    case conn.private[:backplane_endpoint] do
      %Endpoint{name: name} -> {:endpoint, name, :v1}
      _ -> :v1
    end
  end

  defp check_endpoint_model(conn, model_string) do
    case conn.private[:backplane_endpoint] do
      %Endpoint{} = endpoint ->
        if Endpoints.model_allowed?(endpoint, model_string),
          do: :ok,
          else: {:error, :model_not_allowed}

      _ ->
        :ok
    end
  end

  defp reject_model_not_allowed(conn, api_type, access) do
    conn = send_model_not_allowed(conn, api_type)

    finalize_access(access, conn, :error,
      error_kind: :validation,
      error_code: "model_not_allowed",
      error_reason: :model_not_allowed
    )

    conn
  end

  defp send_model_not_allowed(conn, :anthropic) do
    send_json(conn, 403, %{
      "type" => "error",
      "error" => %{
        "type" => "permission_error",
        "message" => "Model is not allowed for this endpoint"
      }
    })
  end

  defp send_model_not_allowed(conn, _api_type) do
    send_json(conn, 403, %{
      "error" => %{
        "message" => "Model is not allowed for this endpoint",
        "type" => "invalid_request_error",
        "code" => "model_not_allowed"
      }
    })
  end

  defp reject_codex_chat_completions(
         %Plug.Conn{request_path: "/v1/chat/completions"},
         %Provider{preset_key: "openai-codex"}
       ),
       do: {:error, :codex_requires_responses_api}

  defp reject_codex_chat_completions(_conn, _provider), do: :ok

  defp proxy_embedding_request(conn) do
    raw_body = conn.assigns[:raw_body] || ""

    case parse_embedding_request(conn, raw_body) do
      {:ok, request, :omitted} ->
        resolve_default_embedding_request(conn, request)

      {:ok, request, {:explicit, model}} ->
        resolve_explicit_embedding_request(conn, request, model)

      {:error, :invalid_model} ->
        access = AccessEvent.start(conn, "embeddings", :openai)
        conn = send_model_error(conn, :openai, :no_model)

        finalize_access(access, conn, :error,
          error_kind: :validation,
          error_code: "invalid_model",
          error_reason: :invalid_model
        )

        conn

      :legacy ->
        proxy_legacy_embedding_request(conn)
    end
  end

  defp parse_embedding_request(conn, raw_body) do
    content_type =
      case get_req_header(conn, "content-type") do
        [] -> ["application/json"]
        header -> header
      end

    with {:ok, %{type: :json, params: params} = request} <-
           Backplane.LLM.OpenAI.Request.parse(raw_body, content_type) do
      if Map.has_key?(params, "model") do
        case params["model"] do
          model when is_binary(model) and byte_size(model) in 1..1024 ->
            {:ok, request, {:explicit, model}}

          _ ->
            # Explicit null, empty, non-string, or oversized model must fail
            # validation rather than falling back to a configured default.
            {:error, :invalid_model}
        end
      else
        {:ok, request, :omitted}
      end
    else
      _ -> :legacy
    end
  end

  defp resolve_default_embedding_request(conn, request) do
    case Backplane.LLM.OpenAI.Service.resolve(:embeddings, nil) do
      {:ok, route} ->
        case check_endpoint_default_model(conn, route) do
          :ok ->
            Backplane.LLM.OpenAI.Dispatch.proxy(conn, route, request, "embeddings")

          {:error, :model_not_allowed} ->
            access =
              conn
              |> AccessEvent.start("embeddings", :openai)
              |> AccessEvent.put_requested_model(route.requested_model)
              |> AccessEvent.put_resolution(route.provider, route.raw_model, route.api)

            reject_model_not_allowed(conn, :openai, access)
        end

      {:error, :ambiguous_model} ->
        Backplane.LLM.OpenAI.Dispatch.error(conn, :ambiguous_model)

      {:error, _reason} ->
        proxy_legacy_embedding_request(conn)
    end
  end

  defp resolve_explicit_embedding_request(conn, request, model) do
    with :ok <- check_endpoint_model(conn, model),
         {:ok, route} <- native_embedding_route(model) do
      Backplane.LLM.OpenAI.Dispatch.proxy(conn, route, request, "embeddings")
    else
      {:error, :model_not_allowed} ->
        access =
          conn
          |> AccessEvent.start("embeddings", :openai)
          |> AccessEvent.put_requested_model(model)

        reject_model_not_allowed(conn, :openai, access)

      {:error, :ambiguous_model} ->
        Backplane.LLM.OpenAI.Dispatch.error(conn, :ambiguous_model)

      _ ->
        proxy_legacy_embedding_request(conn)
    end
  end

  defp check_endpoint_default_model(conn, route) do
    case conn.private[:backplane_endpoint] do
      %Endpoint{} = endpoint ->
        if Endpoints.model_allowed?(endpoint, route.raw_model) or
             Endpoints.model_allowed?(endpoint, "#{route.provider.name}/#{route.raw_model}"),
           do: :ok,
           else: {:error, :model_not_allowed}

      _ ->
        :ok
    end
  end

  defp native_embedding_route(model) do
    case Embedding.native_route(model) do
      :not_configured -> Backplane.LLM.OpenAI.Service.resolve(:embeddings, model)
      result -> result
    end
  end

  defp proxy_legacy_embedding_request(conn) do
    access = AccessEvent.start(conn, "embeddings", :openai)
    raw_body = conn.assigns[:raw_body] || ""

    case ModelExtractor.extract(raw_body) do
      {:error, reason} ->
        conn = send_model_error(conn, :openai, reason)

        finalize_access(access, conn, :error,
          error_kind: :validation,
          error_code: error_code_for_model_error(reason),
          error_reason: reason
        )

        conn

      {:ok, model_string} ->
        access = AccessEvent.put_requested_model(access, model_string)

        with :ok <- check_endpoint_model(conn, model_string),
             {:ok, provider, raw_model} <- Embedding.resolve_model(model_string),
             {:ok, rewritten_body} <-
               ModelExtractor.replace_model(raw_body, model_string, raw_model),
             {:ok, auth_headers} <- Embedding.build_auth_headers(provider) do
          access =
            AccessEvent.put_resolution(access, provider, raw_model, nil)

          if provider.host_service_id do
            access = AccessEvent.mark_upstream_start(access)

            result_conn =
              Backplane.LLM.HostProxy.call(
                strip_client_authentication(conn),
                provider.host_service_id,
                :openai_embeddings,
                auth_headers,
                body: rewritten_body
              )

            finalize_access(access, result_conn, outcome_for_conn(result_conn),
              api_surface: :openai,
              status: result_conn.status
            )

            result_conn
          else
            conn =
              if base_url_has_path?(provider.base_url),
                do: strip_repeated_request_prefix(conn, "v1"),
                else: conn

            upstream = build_embedding_upstream(provider, auth_headers)
            do_embedding_proxy(conn, upstream, rewritten_body, access)
          end
        else
          {:error, :model_not_allowed} ->
            reject_model_not_allowed(conn, :openai, access)

          {:error, :no_provider} ->
            conn = send_not_found(conn, :openai, model_string)

            finalize_access(access, conn, :error,
              error_kind: :routing,
              error_code: "model_not_found",
              error_reason: :no_provider
            )

            conn

          {:error, :invalid_json} ->
            conn = send_model_error(conn, :openai, :invalid_json)

            finalize_access(access, conn, :error,
              error_kind: :validation,
              error_code: "invalid_json",
              error_reason: :invalid_json
            )

            conn

          {:error, _} ->
            conn = send_error(conn, :openai, 503, "Provider credential not configured")

            finalize_access(access, conn, :error,
              error_kind: :auth,
              error_code: "credential_missing",
              error_reason: "credential_missing"
            )

            conn
        end
    end
  end

  defp fetch_provider_api(%Provider{} = provider, api_type) do
    case Enum.find(
           ProviderApi.list_for_provider(provider.id),
           &(&1.api_surface == api_type and &1.enabled)
         ) do
      %ProviderApi{} = provider_api -> {:ok, provider_api}
      nil -> {:error, :no_provider}
    end
  end

  defp upstream_request_conn(conn, :openai, %ProviderApi{} = provider_api) do
    if base_url_has_path?(provider_api.base_url) do
      strip_repeated_request_prefix(conn, "v1")
    else
      conn
    end
  end

  defp upstream_request_conn(conn, _api_type, _provider_api), do: conn

  defp base_url_has_path?(base_url) do
    case URI.parse(base_url).path do
      nil -> false
      "" -> false
      "/" -> false
      _path -> true
    end
  end

  defp build_upstream(provider, %ProviderApi{} = provider_api, auth_headers) do
    uri = URI.parse(provider_api.base_url)

    path_prefix =
      case uri.path do
        nil -> nil
        "/" -> nil
        "" -> nil
        path -> String.trim_trailing(path, "/")
      end

    %Upstream{
      scheme: String.to_existing_atom(uri.scheme || "https"),
      host: uri.host,
      port: uri.port || if(uri.scheme == "https", do: 443, else: 80),
      path_prefix_rewrite: path_prefix,
      request_timeout: 300_000,
      first_byte_timeout: 120_000,
      connect_timeout: 10_000,
      max_request_body_size: 50_000_000,
      max_response_body_size: 50_000_000,
      proxy: Backplane.OutboundProxies.relay(provider),
      inject_request_headers: auth_headers,
      host_forward_mode: :rewrite_to_upstream,
      metadata: %{provider_api_id: provider_api.id, api_surface: provider_api.api_surface}
    }
  end

  defp proxy_auth_headers(_provider, %{responses_lifecycle: true}, :openai_responses, _api_type),
    do: {:ok, []}

  defp proxy_auth_headers(provider, provider_api, _client_protocol, api_type),
    do: CredentialPlug.build_auth_headers(provider, api_type, provider_api)

  defp build_embedding_upstream(%Embedding.Provider{} = provider, auth_headers) do
    uri = URI.parse(provider.base_url)

    path_prefix =
      case uri.path do
        nil -> nil
        "/" -> nil
        "" -> nil
        path -> String.trim_trailing(path, "/")
      end

    %Upstream{
      scheme: String.to_existing_atom(uri.scheme || "https"),
      host: uri.host,
      port: uri.port || if(uri.scheme == "https", do: 443, else: 80),
      path_prefix_rewrite: path_prefix,
      request_timeout: 300_000,
      first_byte_timeout: 120_000,
      connect_timeout: 10_000,
      max_request_body_size: 50_000_000,
      max_response_body_size: 50_000_000,
      inject_request_headers: auth_headers,
      host_forward_mode: :rewrite_to_upstream,
      proxy: Backplane.OutboundProxies.relay(provider),
      metadata: %{embedding_provider_id: provider.id}
    }
  end

  defp do_proxy(
         conn,
         upstream,
         provider,
         {requested_model, raw_model},
         rewritten_body,
         client_protocol,
         access,
         provider_api
       ) do
    api_type = api_type(client_protocol)
    stream? = is_stream_request?(rewritten_body)

    upstream =
      if conn.private[:backplane_internal] do
        %{
          upstream
          | first_byte_timeout: MemoryStream.first_token_timeout(),
            response_stream_idle_timeout: :infinity,
            request_timeout: MemoryStream.connection_timeout()
        }
      else
        upstream
      end

    access =
      access
      |> AccessEvent.put_resolution(provider, raw_model, provider_api_from_upstream(upstream))
      |> then(fn acc -> if stream?, do: AccessEvent.mark_stream(acc), else: acc end)
      |> AccessEvent.prepare_response_observation()
      |> AccessEvent.mark_upstream_start()

    response_observer =
      if AccessEvent.response_observation?(access) do
        fn chunk -> AccessEvent.scan_stream_chunk(access, chunk) end
      end

    opts =
      [body: rewritten_body]
      |> then(fn opts ->
        if response_observer do
          opts
          |> Keyword.put(:on_response_chunk, response_observer)
          |> Keyword.put(:on_response_body, response_observer)
        else
          opts
        end
      end)
      |> response_content_type(client_protocol, stream?)
      |> response_model_mapping(client_protocol, requested_model, raw_model, stream?)

    conn = strip_client_authentication(conn)

    AccessEvent.with_failure_logging(access, conn, fn ->
      result_conn =
        if client_protocol == :openai_responses do
          Backplane.LLM.ResponsesLifecycle.create(conn, upstream, provider, provider_api, opts)
        else
          HttpPlug.call(conn, upstream, opts)
        end

      finalize_access(access, result_conn, outcome_for_conn(result_conn),
        api_surface: api_type,
        status: result_conn.status
      )

      result_conn
    end)
  end

  defp do_host_proxy(
         conn,
         provider,
         provider_api,
         protocol,
         {requested_model, raw_model},
         body,
         headers,
         access
       ) do
    stream? = is_stream_request?(body)

    access =
      access
      |> AccessEvent.put_resolution(provider, raw_model, provider_api)
      |> then(fn acc -> if stream?, do: AccessEvent.mark_stream(acc), else: acc end)
      |> AccessEvent.prepare_response_observation()
      |> AccessEvent.mark_upstream_start()

    opts =
      [body: body]
      |> then(fn opts ->
        if AccessEvent.response_observation?(access) do
          callback = fn bytes -> AccessEvent.scan_stream_chunk(access, bytes) end
          Keyword.merge(opts, on_response_chunk: callback, on_response_body: callback)
        else
          opts
        end
      end)
      |> response_content_type(protocol, stream?)
      |> response_model_mapping(protocol, requested_model, raw_model, stream?)

    AccessEvent.with_failure_logging(access, conn, fn ->
      result_conn =
        Backplane.LLM.HostProxy.call(
          strip_client_authentication(conn),
          provider.host_service_id,
          protocol,
          headers,
          opts
        )

      finalize_access(access, result_conn, outcome_for_conn(result_conn),
        api_surface: api_type(protocol),
        status: result_conn.status
      )

      result_conn
    end)
  end

  # Some Responses providers send SSE frames without a Content-Type. Supply the
  # protocol default before stream mappers and downstream clients see the headers.
  defp response_content_type(opts, :openai_responses, true),
    do: Keyword.put(opts, :default_response_content_type, "text/event-stream")

  defp response_content_type(opts, _protocol, _stream?), do: opts

  defp response_model_mapping(opts, _client_protocol, model, model, _stream?), do: opts

  defp response_model_mapping(opts, client_protocol, requested_model, raw_model, true) do
    Keyword.put(
      opts,
      :response_stream_mapper,
      {Backplane.LLM.ModelResponse.StreamMapper,
       %{
         protocol: client_protocol,
         requested_model: requested_model,
         resolved_model: raw_model
       }}
    )
  end

  defp response_model_mapping(opts, :openai_responses, requested_model, raw_model, false) do
    Keyword.put(opts, :map_response_body, fn body ->
      Backplane.LLM.ModelResponse.normalize_responses_body(body, requested_model, raw_model)
    end)
  end

  defp response_model_mapping(opts, :anthropic_messages, requested_model, raw_model, false) do
    Keyword.put(opts, :map_response_body, fn body ->
      Backplane.LLM.ModelResponse.normalize_anthropic_body(body, requested_model, raw_model)
    end)
  end

  defp response_model_mapping(opts, _client_protocol, requested_model, raw_model, false) do
    Keyword.put(opts, :map_response_body, fn body ->
      Backplane.LLM.ModelResponse.normalize_body(body, requested_model, raw_model)
    end)
  end

  defp do_embedding_proxy(conn, upstream, rewritten_body, access) do
    access = AccessEvent.mark_upstream_start(access)

    conn = strip_client_authentication(conn)

    AccessEvent.with_failure_logging(access, conn, fn ->
      result_conn = HttpPlug.call(conn, upstream, body: rewritten_body)

      finalize_access(access, result_conn, outcome_for_status(result_conn.status),
        api_surface: :openai,
        status: result_conn.status
      )

      result_conn
    end)
  end

  defp is_stream_request?(body) when is_binary(body) do
    case Formata.JSON.decode(body) do
      {:ok, %{"stream" => true}} -> true
      _ -> false
    end
  end

  defp operation_for_path("/v1/messages"), do: "messages"
  defp operation_for_path("/v1/chat/completions"), do: "chat_completions"
  defp operation_for_path("/v1/responses"), do: "responses"
  defp operation_for_path("/v1/embeddings"), do: "embeddings"
  defp operation_for_path(_), do: "proxy"

  defp api_type(:anthropic_messages), do: :anthropic

  defp api_type(protocol) when protocol in [:openai_chat_completions, :openai_responses],
    do: :openai

  # Client authentication is a Backplane concern. Remove every supported inbound
  # credential carrier before Relayixir injects the selected provider credential.
  defp strip_client_authentication(conn) do
    Enum.reduce(
      [
        "authorization",
        "x-api-key",
        "api-key",
        "x-goog-api-key",
        "cookie",
        "proxy-authorization",
        "x-backplane-diagnostics-origin",
        "x-backplane-diagnostics-origin-token"
      ],
      conn,
      &delete_req_header(&2, &1)
    )
  end

  defp outcome_for_status(status) when status in 200..299, do: :success
  defp outcome_for_status(_), do: :error

  defp outcome_for_conn(%Plug.Conn{private: %{relayixir_downstream_disconnected: true}}),
    do: :cancelled

  defp outcome_for_conn(%Plug.Conn{private: %{relayixir_proxy_error: _reason}}), do: :error

  defp outcome_for_conn(%Plug.Conn{status: status}), do: outcome_for_status(status)

  defp check_rate_limit(provider) do
    case RateLimiter.check(provider.id, provider.rpm_limit) do
      :ok -> :ok
      {:error, retry_after} -> {:error, :rate_limited, retry_after, provider}
    end
  end

  defp error_code_for_model_error(:no_model), do: "missing_required_parameter"
  defp error_code_for_model_error(:invalid_json), do: "invalid_json"

  defp finalize_access(access, conn, outcome, opts) do
    access =
      case Keyword.get(opts, :provider) do
        %Provider{} = provider ->
          AccessEvent.put_resolution(
            access,
            provider,
            access.resolved_model || access.requested_model,
            nil
          )

        _ ->
          access
      end

    status = Keyword.get(opts, :status, conn.status)
    AccessEvent.finalize(access, conn, outcome, Keyword.put(opts, :status, status))
  end

  defp provider_api_from_upstream(%Upstream{metadata: %{provider_api_id: id}})
       when is_binary(id) do
    %ProviderApi{id: id}
  end

  defp provider_api_from_upstream(_), do: nil

  # ── Error helpers ─────────────────────────────────────────────────────────────

  defp send_rate_limit_error(conn, :anthropic, retry_after) do
    conn
    |> put_resp_header("retry-after", to_string(retry_after))
    |> send_json(429, %{
      "type" => "error",
      "error" => %{
        "type" => "rate_limit_error",
        "message" => "Provider rate limit exceeded. Retry after #{retry_after} seconds."
      }
    })
  end

  defp send_rate_limit_error(conn, _api_type, retry_after) do
    conn
    |> put_resp_header("retry-after", to_string(retry_after))
    |> send_json(429, %{
      "error" => %{
        "message" => "Provider rate limit exceeded. Retry after #{retry_after} seconds.",
        "type" => "rate_limit_error",
        "code" => "rate_limit_exceeded"
      }
    })
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Formata.JSON.encode!(body))
  end

  defp send_not_found(conn, :anthropic, model) do
    send_json(conn, 404, %{
      "type" => "error",
      "error" => %{
        "type" => "not_found_error",
        "message" => "Model '#{model}' not found"
      }
    })
  end

  defp send_not_found(conn, :openai, model) do
    send_json(conn, 404, %{
      "error" => %{
        "message" => "The model '#{model}' does not exist",
        "type" => "invalid_request_error",
        "code" => "model_not_found"
      }
    })
  end

  defp send_api_type_mismatch(conn, :anthropic_messages, model, _provider) do
    send_json(conn, 400, %{
      "type" => "error",
      "error" => %{
        "type" => "invalid_request_error",
        "message" =>
          "Model '#{model}' is not available via the Anthropic Messages API, and no complete translation route is configured. Use a model with a native Anthropic Messages surface."
      }
    })
  end

  defp send_api_type_mismatch(conn, client_protocol, model, _provider)
       when client_protocol in [:openai_chat_completions, :openai_responses] do
    api_name =
      case client_protocol do
        :openai_chat_completions -> "OpenAI Chat Completions API"
        :openai_responses -> "OpenAI Responses API"
      end

    send_json(conn, 400, %{
      "error" => %{
        "message" =>
          "Model '#{model}' is not available via the #{api_name}, and no complete translation route is configured. Use a model with a native #{api_name} surface.",
        "type" => "invalid_request_error",
        "code" => "api_type_mismatch"
      }
    })
  end

  defp send_codex_rejection(conn) do
    send_json(conn, 400, %{
      "error" => %{
        "type" => "unsupported_api_surface",
        "code" => "codex_requires_responses_api",
        "message" => "OpenAI Codex providers support the Responses API only."
      }
    })
  end

  defp send_unsupported_translation(conn, api_type, requested_protocol, native_protocols) do
    available = native_protocols |> Enum.map_join(", ", &to_string/1)

    message =
      "The selected provider does not expose #{requested_protocol} natively, and Backplane " <>
        "has no complete translation route for this protocol pair. Available native protocols: " <>
        if(available == "", do: "none", else: available)

    case api_type do
      :anthropic ->
        send_json(conn, 422, %{
          "type" => "error",
          "error" => %{
            "type" => "unsupported_api_surface",
            "code" => "unsupported_protocol_translation",
            "message" => message
          }
        })

      :openai ->
        send_json(conn, 422, %{
          "error" => %{
            "type" => "unsupported_api_surface",
            "code" => "unsupported_protocol_translation",
            "message" => message
          }
        })
    end
  end

  defp send_model_error(conn, :anthropic, :no_model) do
    send_json(conn, 400, %{
      "type" => "error",
      "error" => %{
        "type" => "invalid_request_error",
        "message" => "Missing required field: model"
      }
    })
  end

  defp send_model_error(conn, :openai, :no_model) do
    send_json(conn, 400, %{
      "error" => %{
        "message" => "Missing required field: model",
        "type" => "invalid_request_error",
        "code" => "missing_required_parameter"
      }
    })
  end

  defp send_model_error(conn, :anthropic, :invalid_json) do
    send_json(conn, 400, %{
      "type" => "error",
      "error" => %{
        "type" => "invalid_request_error",
        "message" => "Invalid JSON body"
      }
    })
  end

  defp send_model_error(conn, :openai, :invalid_json) do
    send_json(conn, 400, %{
      "error" => %{
        "message" => "Invalid JSON body",
        "type" => "invalid_request_error",
        "code" => "invalid_json"
      }
    })
  end

  defp send_error(conn, :anthropic, status, message) do
    send_json(conn, status, %{
      "type" => "error",
      "error" => %{
        "type" => "api_error",
        "message" => message
      }
    })
  end

  defp send_error(conn, _api_type, status, message) do
    send_json(conn, status, %{
      "error" => %{
        "message" => message,
        "type" => "api_error",
        "code" => "proxy_error"
      }
    })
  end

  @doc false
  def call(conn, opts) do
    super(conn, opts)
  rescue
    _e in Plug.Parsers.ParseError ->
      Logger.warning("LLM Router: malformed request body")

      send_resp(
        conn,
        400,
        Formata.JSON.encode!(%{
          "error" => %{
            "message" => "Malformed request body",
            "type" => "invalid_request_error",
            "code" => "invalid_json"
          }
        })
      )

    _e in Plug.Parsers.RequestTooLargeError ->
      Logger.warning("LLM Router: request body too large")

      send_resp(
        conn,
        413,
        Formata.JSON.encode!(%{
          "error" => %{
            "message" => "Request body too large",
            "type" => "invalid_request_error",
            "code" => "request_too_large"
          }
        })
      )
  end
end
