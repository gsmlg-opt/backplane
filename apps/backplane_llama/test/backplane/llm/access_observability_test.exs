defmodule Backplane.LLM.AccessObservabilityTest do
  use Backplane.LLM.ObservabilityCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Backplane.Embedding

  alias Backplane.LLM.{
    ModelResolver,
    Provider,
    ProviderApi,
    ProviderModel,
    ProviderModelSurface,
    RateLimiter,
    Router
  }

  alias Backplane.Observability.Context
  alias Backplane.Settings.Credentials

  @moduletag observability_v2: true

  test "persists a response adapter exception without replaying Responses", %{openai: openai} do
    context = Context.root()
    payload = Formata.JSON.encode!(%{"model" => openai.model, "input" => "hi", "stream" => true})

    request =
      conn(:post, "/v1/responses", payload)
      |> put_req_header("content-type", "application/json")
      |> Context.put(context)

    {_, state} = request.adapter
    request = %{request | adapter: {__MODULE__.FailingResponseAdapter, state}}

    error =
      assert_raise Plug.Conn.WrapperError, fn ->
        Router.call(request, Router.init([]))
      end

    assert %Plug.Conn.NotSentError{message: "private-response-exception"} = error.reason

    flush_logs!()
    assert Agent.get(__MODULE__.SubmissionStore, & &1) == 1
    assert Backplane.Repo.aggregate(Backplane.LLM.ProxyRequest, :count, :id) == 1
    log = log_for_request(context.request_id)
    assert log.status == 500
    assert log.outcome == "error"
    assert log.provider_name == "obs-openai"
    assert log.requested_model == openai.model
    assert log.error_code == "Plug.Conn.NotSentError"
    assert log.stream
    refute inspect(log) =~ "private-response-exception"
  end

  test "persists JSON parse failures without recording request fragments" do
    context = Context.root()

    request =
      conn(:post, "/v1/responses", ~s({"private-prompt-sentinel":invalid}))
      |> put_req_header("content-type", "application/json")
      |> Context.put(context)

    logs =
      ExUnit.CaptureLog.capture_log(fn ->
        result = Router.call(request, Router.init([]))
        assert result.status == 400
        assert Formata.JSON.decode!(result.resp_body)["error"]["code"] == "invalid_json"
      end)

    flush_logs!()
    assert Backplane.Repo.aggregate(Backplane.LLM.ProxyRequest, :count, :id) == 1
    log = log_for_request(context.request_id)
    assert log.status == 400
    assert log.error_kind == "validation"
    assert log.error_code == "invalid_json"
    assert log.provider_id == nil
    refute inspect(log) =~ "private-prompt-sentinel"
    refute logs =~ "private-prompt-sentinel"
  end

  test "persists body timeouts and bad request failures before model resolution" do
    for {read_failure, status, code} <- [
          {:timeout, 408, "Plug.TimeoutError"},
          {:closed, 400, "Plug.BadRequestError"}
        ] do
      context = Context.root()

      request =
        conn(:post, "/v1/responses", "")
        |> put_req_header("content-type", "application/json")
        |> Context.put(context)

      {_, state} = request.adapter
      state = Map.put(state, :read_failure, read_failure)
      request = %{request | adapter: {__MODULE__.FailingReadAdapter, state}}

      assert catch_error(Router.call(request, Router.init([])))
      flush_logs!()
      log = log_for_request(context.request_id)
      assert log.status == status
      assert log.error_code == code
      assert log.provider_id == nil
    end

    assert Backplane.Repo.aggregate(Backplane.LLM.ProxyRequest, :count, :id) == 2
  end

  test "persists body size rejection without retaining the partial request" do
    context = Context.root()

    request =
      conn(:post, "/v1/responses", "")
      |> put_req_header("content-type", "application/json")
      |> Context.put(context)

    {_, state} = request.adapter

    request = %{
      request
      | adapter: {__MODULE__.FailingReadAdapter, Map.put(state, :read_failure, :too_large)}
    }

    result = Router.call(request, [])
    assert result.status == 413
    flush_logs!()
    log = log_for_request(context.request_id)
    assert log.error_code == "request_too_large"
    assert log.status == 413
    refute inspect(log) =~ "private-partial-body"
  end

  test "records the local Codex Chat Completions rejection", %{openai_provider: provider} do
    {:ok, _} =
      Credentials.store_device_token("obs-codex-cred", "openai_oauth", %{
        "type" => "codex_device_oauth",
        "access_token" => "fixture-access-token",
        "refresh_token" => "fixture-refresh-token",
        "expires_at" => System.system_time(:millisecond) + 3_600_000
      })

    {:ok, _} =
      Provider.update(provider, %{preset_key: "openai-codex", credential: "obs-codex-cred"})

    ModelResolver.clear_cache()

    result =
      llm_request(:post, "/v1/chat/completions", %{
        "model" => "obs-openai/gpt-obs",
        "messages" => []
      })

    assert result.status == 400
    flush_logs!()
    assert Backplane.Repo.aggregate(Backplane.LLM.ProxyRequest, :count, :id) == 1
    assert log_for_request(result).error_code == "codex_requires_responses_api"
  end

  test "persists non-stream response exceptions for chat, Messages and embeddings", ctx do
    for {path, model, body} <- [
          {"/v1/chat/completions", ctx.openai.model, %{"messages" => []}},
          {"/v1/messages", ctx.anthropic.model, %{"messages" => [], "max_tokens" => 16}},
          {"/v1/embeddings", "obs-embed/#{ctx.embedding.model.model}", %{"input" => "hi"}}
        ] do
      context = Context.root()

      request =
        conn(:post, path, Formata.JSON.encode!(Map.put(body, "model", model)))
        |> put_req_header("content-type", "application/json")
        |> Context.put(context)

      {_, state} = request.adapter
      request = %{request | adapter: {__MODULE__.FailingResponseAdapter, state}}

      error = assert_raise Plug.Conn.WrapperError, fn -> Router.call(request, []) end
      assert %Plug.Conn.NotSentError{} = error.reason
      flush_logs!()
      log = log_for_request(context.request_id)
      assert log.status == 500
      assert log.error_code == "Plug.Conn.NotSentError"
      assert log.requested_model == model
      refute inspect(log) =~ "private-response-exception"
    end

    assert Backplane.Repo.aggregate(Backplane.LLM.ProxyRequest, :count, :id) == 3
  end

  setup do
    auth_token = Application.get_env(:backplane, :auth_token)
    auth_tokens = Application.get_env(:backplane, :auth_tokens)
    Application.delete_env(:backplane, :auth_token)
    Application.delete_env(:backplane, :auth_tokens)

    Credentials.store("obs-anthropic-cred", "sk-ant-obs-test", "llm")
    Credentials.store("obs-openai-cred", "sk-openai-obs-test", "llm")
    Credentials.store("obs-embedding-cred", "sk-embed-obs-test", "llm")

    {:ok, anthropic_upstream} = start_upstream(__MODULE__.AnthropicUpstream)
    {:ok, openai_upstream} = start_upstream(__MODULE__.OpenaiUpstream)
    {:ok, submission_store} = Agent.start_link(fn -> 0 end, name: __MODULE__.SubmissionStore)

    {:ok, anthropic_provider} =
      Provider.create(%{name: "obs-anthropic", credential: "obs-anthropic-cred"})

    {:ok, openai_provider} = Provider.create(%{name: "obs-openai", credential: "obs-openai-cred"})

    anthropic =
      setup_provider_api(anthropic_provider, :anthropic, anthropic_upstream.port, "claude-obs")

    openai = setup_provider_api(openai_provider, :openai, openai_upstream.port, "gpt-obs")

    {:ok, embedding} =
      Embedding.create_provider_with_model(%{
        "name" => "obs-embed",
        "credential" => "obs-embedding-cred",
        "enabled" => "true",
        "base_url" => "http://localhost:#{openai_upstream.port}",
        "default_headers" => "{}",
        "model" => "text-embedding-obs",
        "display_name" => "Obs Embedding",
        "model_enabled" => "true",
        "metadata" => "{}"
      })

    ModelResolver.clear_cache()
    RateLimiter.reset()

    on_exit(fn ->
      Provider.soft_delete(anthropic_provider)
      Provider.soft_delete(openai_provider)
      stop_upstream(anthropic_upstream)
      stop_upstream(openai_upstream)

      try do
        Agent.stop(submission_store)
      catch
        :exit, _ -> :ok
      end

      restore_env(:auth_token, auth_token)
      restore_env(:auth_tokens, auth_tokens)
    end)

    %{
      anthropic: anthropic,
      openai: openai,
      embedding: embedding,
      anthropic_provider: anthropic_provider,
      openai_provider: openai_provider
    }
  end

  test "only in-process Memory calls persist the internal client label", ctx do
    alias Backplane.LLM.LogQuery
    headers = [{"x-backplane-memory-origin", "agent"}, {"x-backplane-memory-capture", "skip"}]
    responses = %{model: ctx.openai.model, input: "hi"}

    messages = %{
      model: ctx.anthropic.model,
      messages: [%{role: "user", content: "hi"}],
      max_tokens: 64
    }

    embedding = %{model: "obs-embed/#{ctx.embedding.model.model}", input: "hello"}

    assert %{status: 200} = Router.memory_request(:responses, responses, headers)
    assert %{status: 200} = Router.memory_request(:messages, messages, headers)
    assert %{status: 200} = Router.memory_request(:embedding, embedding, headers)
    flush_logs!()
    logs = LogQuery.list()
    assert Enum.sort(Enum.map(logs, & &1.operation)) == ["embeddings", "messages", "responses"]

    for log <- logs do
      assert log.metadata["client_name"] == "[internal]"
      assert log.client_name == "[internal]"
      assert LogQuery.get(log.id).client_name == "[internal]"
      assert is_nil(log.client_id)
      assert is_nil(log.client_ip)
    end

    conn =
      conn(:post, "/v1/responses", Formata.JSON.encode!(responses))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-backplane-memory-origin", "agent")
      |> put_req_header("x-backplane-memory-capture", "skip")
      |> Context.put(Context.root())
      |> Router.call([])

    assert conn.status == 200
    flush_logs!()
    refute LogQuery.get(log_for_request(conn).id).client_name == "[internal]"
  end

  test "records OpenAI non-stream success", %{openai: openai} do
    conn =
      llm_request(:post, "/v1/chat/completions", %{
        "model" => openai.model,
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    assert conn.status == 200
    flush_logs!()

    log = log_for_request(conn)
    assert log.operation == "chat_completions"
    assert log.api_surface == "openai_chat_completions"
    assert log.outcome == "success"
    assert log.requested_model == openai.model
    assert log.input_tokens == 3
    assert log.output_tokens == 5
    assert is_binary(log.event_id)
    assert is_binary(log.request_id)
    assert log.raw_request == nil
    assert log.raw_response == nil
  end

  test "records shared Responses facts for non-streaming business logs", %{openai: openai} do
    conn =
      llm_request(:post, "/v1/responses", %{
        "model" => openai.model,
        "input" => "hi"
      })

    assert conn.status == 200
    assert Formata.JSON.decode!(conn.resp_body)["id"] == "resp_obs"
    flush_logs!()

    log = log_for_request(conn)
    assert log.operation == "responses"
    assert log.input_tokens == 12
    assert log.output_tokens == 7
    assert log.cached_tokens == 4
    assert log.reasoning_tokens == 2
    assert log.provider_request_id == "resp_obs"

    assert get_in(log.metadata, ["protocol_observation", "implementation"]) =~
             "OpenAIResponsesObserver"

    assert get_in(log.metadata, ["protocol_observation", "protocol_terminal"]) == "completed"
  end

  test "records shared Responses facts for SSE including trailing usage", %{openai: openai} do
    conn =
      llm_request(:post, "/v1/responses", %{
        "model" => openai.model,
        "input" => "hi",
        "stream" => true
      })

    assert conn.status == 200
    assert conn.resp_body =~ "response.completed"
    flush_logs!()

    log = log_for_request(conn)
    assert log.stream == true
    assert log.input_tokens == 6
    assert log.output_tokens == 3
    assert log.cached_tokens == 1
    assert log.reasoning_tokens == 1
    assert log.provider_request_id == "resp_obs_stream"
    assert get_in(log.metadata, ["protocol_observation", "terminal_count"]) == 1
  end

  test "records an ordinary Responses downstream disconnect once as cancelled", %{openai: openai} do
    payload = Formata.JSON.encode!(%{"model" => openai.model, "input" => "hi", "stream" => true})
    context = Context.root()

    conn =
      :post
      |> conn("/v1/responses", payload)
      |> put_req_header("content-type", "application/json")
      |> Context.put(context)

    {_adapter, adapter_state} = conn.adapter
    conn = %{conn | adapter: {__MODULE__.ClosedChunkAdapter, adapter_state}}
    conn = Router.call(conn, Router.init([]))

    assert conn.private[:relayixir_downstream_disconnected] == true
    assert Agent.get(__MODULE__.SubmissionStore, & &1) == 1
    flush_logs!()

    assert Backplane.Repo.aggregate(Backplane.LLM.ProxyRequest, :count, :id) == 1

    log = log_for_request(conn)
    assert log.outcome == "cancelled"
    assert log.error_kind == "client_disconnect"
    assert log.error_code == "client_disconnect"

    assert get_in(log.metadata, ["protocol_observation", "implementation"]) =~
             "OpenAIResponsesObserver"

    assert get_in(log.metadata, ["protocol_observation", "observation_status"]) == "incomplete"
  end

  test "uses shared sanitized Responses error classification", %{openai: openai} do
    conn = llm_request(:post, "/v1/responses", %{"model" => openai.model, "input" => "fail"})
    assert conn.status == 400
    flush_logs!()

    log = log_for_request(conn)
    assert log.outcome == "error"
    assert log.error_code == "bad_fixture"
    assert log.error_reason == "invalid_request_error"
    refute log.error_reason =~ "secret"
  end

  test "records shared Responses refusal and output-limit meanings", %{openai: openai} do
    refusal =
      llm_request(:post, "/v1/responses", %{"model" => openai.model, "input" => "refusal"})

    assert refusal.status == 200
    assert Formata.JSON.decode!(refusal.resp_body)["status"] == "completed"
    flush_logs!()

    refusal_log = log_for_request(refusal)
    assert refusal_log.outcome == "success"
    assert refusal_log.finish_reason == "refusal"

    output_limit =
      llm_request(:post, "/v1/responses", %{
        "model" => openai.model,
        "input" => "output-limit"
      })

    assert output_limit.status == 200
    assert Formata.JSON.decode!(output_limit.resp_body)["status"] == "incomplete"
    flush_logs!()

    output_limit_log = log_for_request(output_limit)
    assert output_limit_log.outcome == "success"
    assert output_limit_log.finish_reason == "max_output_tokens"

    assert get_in(output_limit_log.metadata, ["protocol_observation", "protocol_terminal"]) ==
             "incomplete"
  end

  test "preserves malformed native body and records incomplete observation", %{openai: openai} do
    conn =
      llm_request(:post, "/v1/responses", %{"model" => openai.model, "input" => "malformed"})

    assert conn.status == 200
    assert conn.resp_body == "{malformed"
    flush_logs!()

    log = log_for_request(conn)
    assert log.input_tokens == nil
    assert get_in(log.metadata, ["protocol_observation", "observation_status"]) == "incomplete"
  end

  test "consumes malformed nested Responses facts without changing native bytes", %{
    openai: openai
  } do
    conn =
      llm_request(:post, "/v1/responses", %{
        "model" => openai.model,
        "input" => "malformed-nested"
      })

    expected =
      ~S({"id":"resp_obs_malformed","status":"completed","output":[{"type":"function_call","id":"fc_bad","name":"lookup","arguments":null}],"usage":{"input_tokens":2,"output_tokens":1,"input_tokens_details":1}})

    assert conn.status == 200
    assert conn.resp_body == expected
    flush_logs!()

    log = log_for_request(conn)
    assert log.input_tokens == 2
    assert log.output_tokens == 1
    assert get_in(log.metadata, ["protocol_observation", "observation_status"]) == "incomplete"
    assert get_in(log.metadata, ["protocol_observation", "usage_status"]) == "partial"
  end

  test "records Anthropic non-stream success", %{anthropic: anthropic} do
    conn =
      llm_request(:post, "/v1/messages", %{
        "model" => anthropic.model,
        "max_tokens" => 16,
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    assert conn.status == 200
    flush_logs!()

    log = log_for_request(conn)
    assert log.operation == "messages"
    assert log.outcome == "success"
    assert log.api_surface == "anthropic_messages"
    assert log.input_tokens == 4
    assert log.output_tokens == 6
  end

  test "records embedding success", %{embedding: embedding} do
    model_id = "obs-embed/#{embedding.model.model}"

    conn =
      llm_request(:post, "/v1/embeddings", %{
        "model" => model_id,
        "input" => "hello"
      })

    assert conn.status == 200
    flush_logs!()

    log = log_for_request(conn)
    assert log.operation == "embeddings"
    assert log.outcome == "success"
    assert log.requested_model == model_id
  end

  test "records unknown model routing error" do
    conn =
      llm_request(:post, "/v1/chat/completions", %{
        "model" => "missing/model",
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    assert conn.status == 404
    flush_logs!()

    log = log_for_request(conn)
    assert log.outcome == "error"
    assert log.error_kind == "routing"
    assert log.status == 404
    assert log.provider_id == nil
  end

  test "records API surface mismatch", %{openai: openai} do
    conn =
      llm_request(:post, "/v1/messages", %{
        "model" => openai.model,
        "max_tokens" => 16,
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    assert conn.status == 400
    flush_logs!()

    log = log_for_request(conn)
    assert log.outcome == "error"
    assert log.error_kind == "routing"
    assert log.error_code == "api_type_mismatch"
    assert log.provider_name == "obs-openai"
  end

  test "records rate limit rejection", %{openai_provider: provider} do
    handler_id = "llm-rate-limit-test-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:backplane, :llm_proxy, :request, :stop],
        fn _event, _measurements, metadata, pid -> send(pid, {:llm_stop, metadata}) end,
        test_pid
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    {:ok, provider} = Provider.update(provider, %{rpm_limit: 1})
    provider_id = provider.id
    ModelResolver.clear_cache()

    body = %{
      "model" => "obs-openai/gpt-obs",
      "messages" => [%{"role" => "user", "content" => "hi"}]
    }

    assert llm_request(:post, "/v1/chat/completions", body).status == 200
    assert_receive {:llm_stop, %{attributes: %{"status" => 200, "provider_id" => ^provider_id}}}

    conn = llm_request(:post, "/v1/chat/completions", body)
    assert conn.status == 429
    assert_receive {:llm_stop, %{attributes: %{"status" => 429, "provider_id" => ^provider_id}}}
    assert %Provider{id: ^provider_id} = Backplane.Repo.get(Provider, provider_id)
    flush_logs!()

    log = log_for_request(conn)
    assert log.outcome == "error"
    assert log.error_kind == "rate_limit"
    assert log.status == 429
  end

  test "records missing credential error" do
    cred = "obs-missing-cred-#{System.unique_integer([:positive])}"
    {:ok, _} = Credentials.store(cred, "temporary-key", "llm")

    {:ok, provider} =
      Provider.create(%{
        name: "obs-no-cred-#{System.unique_integer([:positive])}",
        credential: cred
      })

    {:ok, api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "http://localhost:9"
      })

    {:ok, model} =
      ProviderModel.create(%{provider_id: provider.id, model: "ghost", source: :manual})

    {:ok, _} =
      ProviderModelSurface.create(%{
        provider_model_id: model.id,
        provider_api_id: api.id,
        enabled: true
      })

    :ok = Credentials.delete(cred)
    ModelResolver.clear_cache()
    ModelResolver.clear_cache()

    conn =
      llm_request(:post, "/v1/chat/completions", %{
        "model" => "#{provider.name}/ghost",
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    assert conn.status == 503
    flush_logs!()

    log = log_for_request(conn)
    assert log.error_kind == "auth"
    assert log.error_code == "credential_missing"
  end

  test "records upstream 500 error", %{openai: openai} do
    conn =
      llm_request(:post, "/v1/chat/completions", %{
        "model" => openai.model,
        "messages" => [%{"role" => "user", "content" => "fail"}]
      })

    assert conn.status == 500
    flush_logs!()

    log = log_for_request(conn)
    assert log.outcome == "error"
    assert log.status == 500
  end

  test "records stream success with ttft and chunks", %{openai: openai} do
    conn =
      llm_request(:post, "/v1/chat/completions", %{
        "model" => openai.model,
        "stream" => true,
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    assert conn.status == 200
    flush_logs!()

    log = log_for_request(conn)
    assert log.stream == true
    assert log.outcome == "success"
    assert log.stream_chunks >= 2
    assert is_integer(log.ttft_ms)
    assert is_integer(log.stream_duration_ms)
    assert log.metadata["timing"]["basis"] == "first_content"
    assert log.finish_reason in ["stop", nil]
  end

  test "propagates trace context from conn", %{openai: openai} do
    context = Context.root(request_id: "req-obs-1", trace_id: String.duplicate("a", 32))

    conn =
      llm_request(
        :post,
        "/v1/chat/completions",
        %{"model" => openai.model, "messages" => [%{"role" => "user", "content" => "hi"}]},
        context
      )

    assert conn.status == 200
    flush_logs!()

    log = log_for_request(conn)
    assert log.request_id == "req-obs-1"
    assert log.trace_id == String.duplicate("a", 32)
  end

  defp llm_request(method, path, body, context \\ nil) do
    payload = Formata.JSON.encode!(body)
    context = context || Context.root()

    conn(method, path, payload)
    |> put_req_header("content-type", "application/json")
    |> Context.put(context)
    |> Router.call(Router.init([]))
  end

  defp setup_provider_api(provider, api_surface, port, model_name) do
    {:ok, api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: api_surface,
        native_protocols:
          if(api_surface == :openai,
            do: [:openai_chat_completions, :openai_responses],
            else: [:anthropic_messages]
          ),
        base_url: "http://localhost:#{port}"
      })

    {:ok, model} =
      ProviderModel.create(%{provider_id: provider.id, model: model_name, source: :manual})

    {:ok, _surface} =
      ProviderModelSurface.create(%{
        provider_model_id: model.id,
        provider_api_id: api.id,
        enabled: true
      })

    ModelResolver.clear_cache()

    %{
      provider: provider,
      api: api,
      model: "#{provider.name}/#{model_name}"
    }
  end

  defp start_upstream(module) do
    {:ok, pid} = Gaoxy.HTTP.start_link(plug: {module, []}, port: 0)
    %{local: {:ok, {_ip, port}}} = Gaoxy.info(pid, :http)
    {:ok, %{pid: pid, port: port}}
  end

  defp stop_upstream(%{pid: pid}) do
    Gaoxy.stop(pid)
  catch
    :exit, _ -> :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:backplane, key)
  defp restore_env(key, value), do: Application.put_env(:backplane, key, value)

  defmodule AnthropicUpstream do
    use Plug.Router
    plug(Plug.Parsers, parsers: [:json], json_decoder: Formata.JSON)
    plug(:match)
    plug(:dispatch)

    post "/v1/messages" do
      send_json(conn, 200, %{
        "id" => "msg_obs",
        "type" => "message",
        "role" => "assistant",
        "content" => [%{"type" => "text", "text" => "ok"}],
        "model" => conn.body_params["model"],
        "usage" => %{"input_tokens" => 4, "output_tokens" => 6}
      })
    end

    match _, do: send_resp(conn, 404, "")

    defp send_json(conn, status, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Formata.JSON.encode!(body))
    end
  end

  defmodule OpenaiUpstream do
    use Plug.Router
    plug(Plug.Parsers, parsers: [:json], json_decoder: Formata.JSON)
    plug(:match)
    plug(:dispatch)

    post "/v1/chat/completions" do
      if get_in(conn.body_params, ["messages", Access.at(0), "content"]) == "fail" do
        send_json(conn, 500, %{"error" => %{"message" => "upstream failed"}})
      else
        if conn.body_params["stream"] do
          stream(conn)
        else
          send_json(conn, 200, %{
            "id" => "chatcmpl_obs",
            "object" => "chat.completion",
            "model" => conn.body_params["model"],
            "choices" => [
              %{
                "index" => 0,
                "message" => %{"role" => "assistant", "content" => "ok"},
                "finish_reason" => "stop"
              }
            ],
            "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 5, "total_tokens" => 8}
          })
        end
      end
    end

    post "/v1/responses" do
      if Process.whereis(Backplane.LLM.AccessObservabilityTest.SubmissionStore) do
        Agent.update(Backplane.LLM.AccessObservabilityTest.SubmissionStore, &(&1 + 1))
      end

      cond do
        conn.body_params["input"] == "fail" ->
          send_json(conn, 400, %{
            "error" => %{
              "type" => "invalid_request_error",
              "code" => "bad_fixture",
              "message" => "secret prompt must not be logged"
            }
          })

        conn.body_params["input"] == "malformed" ->
          conn |> put_resp_content_type("application/json") |> send_resp(200, "{malformed")

        conn.body_params["input"] == "malformed-nested" ->
          body =
            ~S({"id":"resp_obs_malformed","status":"completed","output":[{"type":"function_call","id":"fc_bad","name":"lookup","arguments":null}],"usage":{"input_tokens":2,"output_tokens":1,"input_tokens_details":1}})

          conn |> put_resp_content_type("application/json") |> send_resp(200, body)

        conn.body_params["input"] == "refusal" ->
          send_json(conn, 200, %{
            "id" => "resp_obs_refusal",
            "status" => "completed",
            "output" => [
              %{
                "type" => "message",
                "content" => [%{"type" => "refusal", "refusal" => "not allowed"}]
              }
            ]
          })

        conn.body_params["input"] == "output-limit" ->
          send_json(conn, 200, %{
            "id" => "resp_obs_limit",
            "status" => "incomplete",
            "incomplete_details" => %{"reason" => "max_output_tokens"},
            "output" => []
          })

        conn.body_params["stream"] ->
          responses_stream(conn)

        true ->
          send_json(conn, 200, %{
            "id" => "resp_obs",
            "object" => "response",
            "status" => "completed",
            "output" => [],
            "usage" => %{
              "input_tokens" => 12,
              "input_tokens_details" => %{"cached_tokens" => 4},
              "output_tokens" => 7,
              "output_tokens_details" => %{"reasoning_tokens" => 2},
              "total_tokens" => 19
            }
          })
      end
    end

    post "/v1/embeddings" do
      send_json(conn, 200, %{
        "object" => "list",
        "data" => [%{"index" => 0, "embedding" => [0.1, 0.2]}],
        "model" => conn.body_params["model"],
        "usage" => %{"prompt_tokens" => 2, "total_tokens" => 2}
      })
    end

    match _, do: send_resp(conn, 404, "")

    defp stream(conn) do
      chunks = [
        ~s({"id":"chatcmpl_obs","choices":[{"delta":{"content":"hi"},"finish_reason":null}]}),
        ~s({"id":"chatcmpl_obs","choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":5,"total_tokens":8}})
      ]

      conn =
        conn
        |> put_resp_content_type("text/event-stream")
        |> send_chunked(200)

      Enum.reduce(chunks, conn, fn chunk, conn ->
        {:ok, conn} = chunk(conn, "data: #{chunk}\n\n")
        conn
      end)
    end

    defp responses_stream(conn) do
      content_done =
        ~s({"type":"response.output_text.done","text":"ok"})

      protocol_done =
        ~s({"type":"response.completed","response":{"id":"resp_obs_stream","status":"completed","usage":{"input_tokens":6,"input_tokens_details":{"cached_tokens":1},"output_tokens":3,"output_tokens_details":{"reasoning_tokens":1},"total_tokens":9}}})

      conn = conn |> put_resp_content_type("text/event-stream") |> send_chunked(200)

      {:ok, conn} =
        chunk(conn, "event: response.output_text.done\r\ndata: #{content_done}\r\n\r\n")

      {:ok, conn} = chunk(conn, "data: #{protocol_done}\n\n")
      conn
    end

    defp send_json(conn, status, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Formata.JSON.encode!(body))
    end
  end

  defmodule ClosedChunkAdapter do
    @behaviour Plug.Conn.Adapter

    defdelegate send_resp(state, status, headers, body), to: Plug.Adapters.Test.Conn

    defdelegate send_file(state, status, headers, path, offset, length),
      to: Plug.Adapters.Test.Conn

    defdelegate send_chunked(state, status, headers), to: Plug.Adapters.Test.Conn
    defdelegate read_req_body(state, opts), to: Plug.Adapters.Test.Conn
    defdelegate inform(state, status, headers), to: Plug.Adapters.Test.Conn
    defdelegate upgrade(state, protocol, opts), to: Plug.Adapters.Test.Conn
    defdelegate push(state, path, headers), to: Plug.Adapters.Test.Conn
    defdelegate get_peer_data(state), to: Plug.Adapters.Test.Conn
    defdelegate get_sock_data(state), to: Plug.Adapters.Test.Conn
    defdelegate get_ssl_data(state), to: Plug.Adapters.Test.Conn
    defdelegate get_http_protocol(state), to: Plug.Adapters.Test.Conn

    def chunk(_state, _body), do: {:error, :closed}
  end

  defmodule FailingResponseAdapter do
    defdelegate read_req_body(state, opts), to: Plug.Adapters.Test.Conn

    def send_resp(_state, _status, _headers, _body),
      do: raise(Plug.Conn.NotSentError, "private-response-exception")

    def send_chunked(_state, _status, _headers),
      do: raise(Plug.Conn.NotSentError, "private-response-exception")
  end

  defmodule FailingReadAdapter do
    defdelegate send_resp(state, status, headers, body), to: Plug.Adapters.Test.Conn

    def read_req_body(%{read_failure: :too_large} = state, _opts),
      do: {:more, "private-partial-body", state}

    def read_req_body(state, _opts), do: {:error, state.read_failure}
    defdelegate get_peer_data(state), to: Plug.Adapters.Test.Conn
  end
end
