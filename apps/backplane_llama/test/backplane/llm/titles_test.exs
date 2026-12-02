defmodule Backplane.LLM.TitlesTest do
  use Backplane.LLM.ObservabilityCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Backplane.LLM.{
    ModelAlias,
    ModelResolver,
    Provider,
    ProviderApi,
    ProviderModel,
    ProviderModelSurface
  }

  alias Backplane.LLM.Titles
  alias Backplane.LLM.Titles.Config
  alias Backplane.Settings
  alias Backplane.Settings.Credentials

  @moduletag observability_v2: true
  @generation_id "71f1e2bb-0c5b-463e-9029-fbcaf36a68e5"

  defmodule NativeProvider do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, opts) do
      {:ok, body, conn} = read_body(conn, length: 32 * 1024)

      send(
        opts[:owner],
        {:provider_request, conn.request_path, conn.req_headers, Formata.JSON.decode!(body)}
      )

      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("x-request-id", "upstream-title-request")
      |> send_resp(200, Formata.JSON.encode!(opts[:response]))
    end
  end

  setup do
    HTTP.Test.verify_on_exit!()
    previous = Application.get_env(:backplane_llama, :titles_http_options)
    previous_resolver = Application.get_env(:backplane_llama, :titles_target_resolver)
    previous_config = Settings.get("llm.titles.config")
    previous_aliases = Settings.get(ModelAlias.provider_setting_key())
    :ok = Settings.set("llm.titles.config", nil)
    :ok = Settings.set(ModelAlias.provider_setting_key(), [])
    ModelResolver.clear_cache()

    on_exit(fn ->
      if previous,
        do: Application.put_env(:backplane_llama, :titles_http_options, previous),
        else: Application.delete_env(:backplane_llama, :titles_http_options)

      if previous_resolver,
        do: Application.put_env(:backplane_llama, :titles_target_resolver, previous_resolver),
        else: Application.delete_env(:backplane_llama, :titles_target_resolver)

      Settings.set("llm.titles.config", previous_config)
      Settings.set(ModelAlias.provider_setting_key(), previous_aliases)
      ModelResolver.clear_cache()
    end)

    {:ok, _} = Credentials.store("titles-provider-key", "title-secret", "llm")
    :ok
  end

  for protocol <- [:openai_chat_completions, :openai_responses, :anthropic_messages] do
    @protocol protocol
    test "#{protocol} sends one native HTTP request and persists real usage without payloads" do
      assert_native_generation(@protocol)
    end
  end

  defp assert_native_generation(protocol) do
    response = native_response(protocol, "“修复会话标题”")

    server =
      start_supervised!(
        {Gaoxy.HTTP, plug: {NativeProvider, owner: self(), response: response}, port: 0}
      )

    {:ok, {_, port}} = Gaoxy.info(server, :http).local
    base_path = if protocol == :anthropic_messages, do: "/prefix", else: "/prefix/v1"
    config = configure(protocol, "http://127.0.0.1:#{port}" <> base_path)
    request = request("private-input-sentinel 修复标题")
    connection = connection()

    assert {:ok, candidate} = Titles.generate(connection, request)
    assert candidate.title == "修复会话标题"
    assert candidate.generation_id == @generation_id
    assert candidate.request_id == get_resp_header(connection, "x-request-id") |> hd()
    assert candidate.policy_version == config.policy_version
    assert_receive {:provider_request, path, headers, body}
    assert path == native_path(protocol)
    assert body["model"] == "gpt-6-luna"
    assert body["stream"] == false
    refute Map.has_key?(body, "tools")
    refute Map.has_key?(body, "previous_response_id")

    assert Map.new(headers)[
             if(protocol == :anthropic_messages, do: "x-api-key", else: "authorization")
           ] ==
             if(protocol == :anthropic_messages,
               do: "title-secret",
               else: "Bearer title-secret"
             )

    if protocol == :openai_responses do
      assert body["store"] == false
      assert body["background"] == false
      assert body["max_output_tokens"] == 256
    end

    if protocol == :openai_chat_completions do
      assert body["store"] == false
      assert body["max_completion_tokens"] == 256
    end

    if protocol == :anthropic_messages, do: assert(body["max_tokens"] == 256)
    flush_logs!()
    log = log_for_request(candidate.request_id)
    assert log.operation == "titles.generate"
    assert log.input_tokens == 11
    assert log.output_tokens == 4
    assert log.attempt_count == 1
    assert log.outcome == "success"
    assert log.provider_request_id == "upstream-title-request"
    assert log.ttft_ms == nil
    assert log.stream_chunks == nil
    assert log.metadata["titles"]["generation_id"] == @generation_id
    assert log.metadata["titles"]["policy_version"] == config.policy_version
    refute inspect(log) =~ "private-input-sentinel"
    refute inspect(log) =~ "修复会话标题"
    refute inspect(log) =~ "title-secret"
    assert log.raw_request == nil
    assert log.raw_response == nil
  end

  for {prefix, expected_path} <- [
        {"/custom", "/custom/v1/messages"},
        {"/custom/v1", "/custom/v1/v1/messages"}
      ] do
    @prefix prefix
    @expected_path expected_path
    test "Anthropic base prefix #{prefix} follows the router path composition" do
      response = native_response(:anthropic_messages, "Generated title")

      server =
        start_supervised!(
          {Gaoxy.HTTP, plug: {NativeProvider, owner: self(), response: response}, port: 0}
        )

      {:ok, {_, port}} = Gaoxy.info(server, :http).local
      configure(:anthropic_messages, "http://127.0.0.1:#{port}" <> @prefix)
      assert {:ok, _} = Titles.generate(connection(), request())
      assert_receive {:provider_request, path, _, _}
      assert path == @expected_path
    end
  end

  test "title dispatch disables independent HTTP/2 unprocessed replay" do
    configure(:openai_responses)

    mock(fn request ->
      assert Keyword.fetch!(request.transport_options, :http2_unprocessed_retry) == false
      HTTP.Test.json(native_response(:openai_responses, "Generated title"))
    end)

    assert {:ok, _} = Titles.generate(connection(), request())
  end

  test "rejected provider output retains observed usage and has one terminal record" do
    configure(:openai_responses)
    mock(fn _ -> HTTP.Test.json(native_response(:openai_responses, "title\nexplanation")) end)
    connection = connection()

    assert {:error, %{status: 502, code: "invalid_title"}} =
             Titles.generate(connection, request())

    flush_logs!()
    log = log_for_request(get_resp_header(connection, "x-request-id") |> hd())
    assert log.input_tokens == 11
    assert log.output_tokens == 4
    assert log.attempt_count == 1
    assert log.error_code == "invalid_title"
    assert Repo.aggregate(ProxyRequest, :count) == 1
  end

  test "declared reasoning options use the lowest supported effort" do
    configure(:openai_responses, "https://titles.example/v1", %{
      model_metadata: %{
        "supported_reasoning_levels" => [%{"effort" => "low"}, %{"effort" => "high"}]
      }
    })

    owner = self()

    mock(fn request ->
      send(owner, {:wire, Formata.JSON.decode!(request.body)})
      HTTP.Test.json(native_response(:openai_responses, "Short title"))
    end)

    assert {:ok, _} = Titles.generate(connection(), request())
    assert_receive {:wire, %{"reasoning" => %{"effort" => "low"}}}
  end

  test "a huge single grapheme cannot produce a success larger than the client response limit" do
    configure(:openai_responses)

    mock(fn _ ->
      HTTP.Test.json(native_response(:openai_responses, "a" <> String.duplicate("́", 5_000)))
    end)

    connection = connection()

    assert {:error, %{status: 502, code: "invalid_title"}} =
             Titles.generate(connection, request())

    flush_logs!()

    assert %{input_tokens: 11, output_tokens: 4} =
             log_for_request(get_resp_header(connection, "x-request-id") |> hd())
  end

  test "protocol decode failures retain known counters without retaining response text" do
    configure(:openai_chat_completions)
    body = native_response(:openai_chat_completions, "private-title-sentinel")

    body = %{
      body
      | choices: [
          %{
            message: %{content: [%{type: "unsupported", text: "private-title-sentinel"}]},
            finish_reason: "stop"
          }
        ]
    }

    mock(fn _ -> HTTP.Test.json(body) end)
    connection = connection()
    assert {:error, %{status: 502}} = Titles.generate(connection, request())
    flush_logs!()
    log = log_for_request(get_resp_header(connection, "x-request-id") |> hd())
    assert log.input_tokens == 11
    assert log.output_tokens == 4
    refute inspect(log) =~ "private-title-sentinel"
  end

  for {protocol, details_field, malformed_value} <- [
        {:openai_responses, :input_tokens_details, 7},
        {:openai_responses, :output_tokens_details, "invalid details"},
        {:openai_chat_completions, :prompt_tokens_details, 7}
      ] do
    @malformed_protocol protocol
    @details_field details_field
    @malformed_value malformed_value

    test "#{protocol} rejects malformed #{details_field} in isolation without disclosing payloads" do
      prompt = "private-prompt-sentinel"
      input = "private-input-sentinel"
      output = "private-response-sentinel"
      configure(@malformed_protocol, "https://titles.example/v1", %{prompt: prompt})

      owner = self()
      valid = native_response(@malformed_protocol, "Concurrent title")
      malformed = native_response(@malformed_protocol, output)
      malformed = update_in(malformed.usage, &Map.put(&1, @details_field, @malformed_value))

      HTTP.Test.expect(__MODULE__, fn _ ->
        HTTP.Test.stream([{:gate, owner, :concurrent_title}, Formata.JSON.encode!(valid)])
      end)

      HTTP.Test.expect(__MODULE__, fn request ->
        assert request.body =~ prompt
        assert request.body =~ input
        HTTP.Test.json(malformed)
      end)

      Application.put_env(:backplane_llama, :titles_http_options,
        adapter: {HTTP.Test, __MODULE__}
      )

      caller_conn = connection()
      [request_id] = get_resp_header(caller_conn, "x-request-id")
      executor = Process.whereis(Titles.Executor)
      previous_level = Logger.level()
      on_exit(fn -> Logger.configure(level: previous_level) end)
      Logger.configure(level: :debug)

      logs =
        ExUnit.CaptureLog.capture_log(fn ->
          concurrent = Task.async(fn -> Titles.generate(connection(), request()) end)
          assert_receive {:http_test_gate, :concurrent_title, producer, gate}, 1_000

          assert {:error, %{status: 502, code: "upstream_failed"} = error} =
                   Titles.generate(caller_conn, request(input))

          assert Process.whereis(Titles.Executor) == executor

          send(producer, {:http_test_release, gate})

          assert {:ok, %{title: "Concurrent title", request_id: concurrent_id}} =
                   Task.await(concurrent)

          flush_logs!()
          assert Repo.aggregate(ProxyRequest, :count) == 2

          failed_log = log_for_request(request_id)

          assert %{input_tokens: 11, output_tokens: 4, total_tokens: 15, attempt_count: 1} =
                   failed_log

          assert %{outcome: "success"} = log_for_request(concurrent_id)
          assert failed_log.raw_request == nil
          assert failed_log.raw_response == nil

          for sentinel <- [prompt, input, output] do
            refute inspect(error) =~ sentinel
            refute inspect(failed_log) =~ sentinel
          end
        end)

      for sentinel <- [prompt, input, output, "title-secret"], do: refute(logs =~ sentinel)
    end
  end

  test "configuration and authorization failures never dispatch upstream" do
    mock(fn _ -> flunk("unexpected provider request") end)
    connection = connection()
    assert {:error, %{status: 503, code: "unconfigured"}} = Titles.generate(connection, request())
    config = configure(:openai_responses)
    assert {:ok, disabled} = Config.set_enabled(config, false)
    assert {:error, %{status: 503, code: "disabled"}} = Titles.generate(connection(), request())
    assert {:ok, _} = Config.set_enabled(disabled, true)

    forbidden =
      put_private(connection(), :backplane_endpoint, %{id: Ecto.UUID.generate(), models: []})

    assert {:error, %{status: 403, code: "model_forbidden"}} =
             Titles.generate(forbidden, request())

    flush_logs!()
    assert Enum.all?(Repo.all(ProxyRequest), &(&1.attempt_count == 0))
  end

  test "credential changes after target resolution are checked before network dispatch" do
    configure(:openai_responses)

    Application.put_env(:backplane_llama, :titles_target_resolver, fn config ->
      {:ok, target} = Config.target(config)

      {:ok, _} =
        Credentials.store("titles-provider-key", "opaque-oauth-data", "llm", %{
          "auth_type" => "openai_oauth"
        })

      {:ok, target}
    end)

    mock(fn _ -> flunk("non-key credential dispatched a request") end)

    assert {:error, %{status: 503, code: "credential_unavailable"}} =
             Titles.generate(connection(), request())

    flush_logs!()
    assert [%{attempt_count: 0}] = Repo.all(ProxyRequest)
  end

  test "slow preparation is admitted, cancelled at the original deadline and observed before dispatch" do
    config =
      configure(:openai_responses, "https://titles.example/v1", %{
        timeout_ms: 1_000,
        max_concurrency: 1
      })

    owner = self()

    Application.put_env(:backplane_llama, :titles_target_resolver, fn _config ->
      send(owner, {:preparing_title, self()})

      receive do
        :release -> {:error, :target_unavailable}
      end
    end)

    mock(fn _ -> flunk("expired preparation dispatched a provider request") end)
    trace_id = String.duplicate("a", 32)

    connection =
      connection()
      |> put_private(:backplane_title_path, "/endpoints/work/api/llm/titles")
      |> Backplane.Observability.Context.put(
        Backplane.Observability.Context.root(trace_id: trace_id)
      )

    task = Task.async(fn -> Titles.generate(connection, request()) end)
    assert_receive {:preparing_title, preparation}, 1_000
    monitor = Process.monitor(preparation)

    assert {:error, %{status: 429, code: "concurrency_limit"}} =
             Titles.generate(connection(), request())

    refute_received {:preparing_title, _}
    assert {:error, %{status: 504, code: "deadline_exceeded"}} = Task.await(task, 2_000)
    assert_receive {:DOWN, ^monitor, :process, ^preparation, _}, 1_000
    assert :sys.get_state(Titles.Executor) == %{}
    flush_logs!()
    log = log_for_request(get_resp_header(connection, "x-request-id") |> hd())
    assert log.attempt_count == 0
    assert log.requested_model == "gpt-6-luna"
    assert log.provider_id == nil
    assert log.path == "/endpoints/work/api/llm/titles"
    assert log.trace_id == trace_id
    assert log.metadata["titles"]["generation_id"] == @generation_id
    assert log.metadata["titles"]["policy_version"] == config.policy_version

    Application.delete_env(:backplane_llama, :titles_target_resolver)
    mock(fn _ -> HTTP.Test.json(native_response(:openai_responses, "Fresh title")) end)
    assert {:ok, %{title: "Fresh title"}} = Titles.generate(connection(), request())
  end

  test "title concurrency is bounded and releases after completion" do
    configure(:openai_responses, "https://titles.example/v1", %{max_concurrency: 1})
    owner = self()
    body = native_response(:openai_responses, "Generated title") |> Formata.JSON.encode!()
    mock(fn _ -> HTTP.Test.stream([{:gate, owner, :held}, body]) end)
    first = Task.async(fn -> Titles.generate(connection(), request()) end)
    assert_receive {:http_test_gate, :held, producer, gate}, 1_000

    assert {:error, %{status: 429, code: "concurrency_limit"}} =
             Titles.generate(connection(), request())

    send(producer, {:http_test_release, gate})
    assert {:ok, _} = Task.await(first)
    second = Task.async(fn -> Titles.generate(connection(), request()) end)
    assert_receive {:http_test_gate, :held, producer, gate}, 1_000
    send(producer, {:http_test_release, gate})
    assert {:ok, _} = Task.await(second)
  end

  test "waiting for admission cannot extend the caller's absolute deadline" do
    configure(:openai_responses, "https://titles.example/v1", %{timeout_ms: 1_000})
    mock(fn _ -> flunk("expired admission dispatched a provider request") end)
    :sys.suspend(Titles.Executor)

    try do
      task = Task.async(fn -> Titles.generate(connection(), request()) end)
      assert {:error, %{status: 504, code: "deadline_exceeded"}} = Task.await(task, 2_000)
    after
      :sys.resume(Titles.Executor)
    end

    assert :sys.get_state(Titles.Executor) == %{}
    flush_logs!()
    assert [%{attempt_count: 0, error_code: "deadline_exceeded"}] = Repo.all(ProxyRequest)
  end

  test "deadline aborts HTTP stream and releases admission without retry" do
    configure(:openai_responses, "https://titles.example/v1", %{
      timeout_ms: 1_000,
      max_concurrency: 1
    })

    owner = self()
    mock(fn _ -> HTTP.Test.stream([{:gate, owner, :timeout}], observer: owner) end)
    task = Task.async(fn -> Titles.generate(connection(), request()) end)
    assert_receive {:http_test_stream, stream, producer}, 1_000
    assert_receive {:http_test_gate, :timeout, ^producer, _}, 1_000
    monitor = Process.monitor(stream)
    assert {:error, %{status: 504}} = Task.await(task, 2_000)
    assert_receive {:DOWN, ^monitor, :process, ^stream, _}, 1_000
    assert :sys.get_state(Titles.Executor) == %{}
    flush_logs!()
    assert [%{attempt_count: 1, error_code: "deadline_exceeded"}] = Repo.all(ProxyRequest)
  end

  test "caller termination aborts HTTP and records cancellation once" do
    configure(:openai_responses)
    owner = self()
    mock(fn _ -> HTTP.Test.stream([{:gate, owner, :cancel}], observer: owner) end)
    task = Task.async(fn -> Titles.generate(connection(), request()) end)
    assert_receive {:http_test_stream, stream, producer}, 1_000
    assert_receive {:http_test_gate, :cancel, ^producer, _}, 1_000
    monitor = Process.monitor(stream)
    Task.shutdown(task, :brutal_kill)
    assert_receive {:DOWN, ^monitor, :process, ^stream, _}, 1_000
    assert :sys.get_state(Titles.Executor) == %{}
    flush_logs!()
    assert [%{attempt_count: 1, outcome: "cancelled"}] = Repo.all(ProxyRequest)
  end

  test "cancellation retains usage when a completed HTTP result is already queued" do
    configure(:openai_responses)
    owner = self()
    body = native_response(:openai_responses, "Generated title") |> Formata.JSON.encode!()
    mock(fn _ -> HTTP.Test.stream([{:gate, owner, :completed}, body]) end)
    task = Task.async(fn -> Titles.generate(connection(), request()) end)
    assert_receive {:http_test_gate, :completed, producer, gate}, 1_000
    [http_task] = Task.Supervisor.children(Titles.TaskSupervisor)
    monitor = Process.monitor(http_task)
    :sys.suspend(Titles.Executor)

    try do
      Task.shutdown(task, :brutal_kill)
      send(producer, {:http_test_release, gate})
      assert_receive {:DOWN, ^monitor, :process, ^http_task, _}, 1_000
    after
      :sys.resume(Titles.Executor)
    end

    assert :sys.get_state(Titles.Executor) == %{}
    flush_logs!()

    assert [%{attempt_count: 1, outcome: "cancelled", input_tokens: 11, output_tokens: 4}] =
             Repo.all(ProxyRequest)
  end

  test "oversize responses, redirects and upstream authentication fail without retry" do
    configure(:openai_responses)

    for response <- [
          HTTP.Test.response(200, String.duplicate("x", 65_537)),
          HTTP.Test.response(302, "", [{"location", "https://other.example"}]),
          HTTP.Test.json(%{error: %{message: "private-provider-error"}}, 401)
        ] do
      HTTP.Test.expect(__MODULE__, fn _ -> response end)

      Application.put_env(:backplane_llama, :titles_http_options,
        adapter: {HTTP.Test, __MODULE__}
      )

      assert {:error, %{status: 502}} = Titles.generate(connection(), request())
    end
  end

  defp configure(protocol, base_url \\ "https://titles.example/v1", attrs \\ %{}) do
    surface = if protocol == :anthropic_messages, do: :anthropic, else: :openai

    {:ok, provider} =
      Provider.create(%{
        name: "titles-provider",
        credential: "titles-provider-key",
        preset_key: if(surface == :anthropic, do: "anthropic", else: nil)
      })

    {:ok, api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: surface,
        native_protocols: [protocol],
        base_url: base_url
      })

    {:ok, model} =
      ProviderModel.create(%{
        provider_id: provider.id,
        model: "gpt-6-luna",
        source: :manual,
        metadata: attrs[:model_metadata] || %{}
      })

    {:ok, _} =
      ProviderModelSurface.create(%{provider_model_id: model.id, provider_api_id: api.id})

    :ok = ModelAlias.add_provider(provider.name)

    assert {:ok, config} =
             Config.save(
               nil,
               Map.merge(%{protocol: protocol}, Map.delete(attrs, :model_metadata))
             )

    assert config.model == "gpt-6-luna"
    config
  end

  defp mock(fun) do
    HTTP.Test.stub(__MODULE__, fun)
    Application.put_env(:backplane_llama, :titles_http_options, adapter: {HTTP.Test, __MODULE__})
  end

  defp connection do
    conn(:post, "/api/llm/titles")
    |> put_resp_header("x-request-id", "title-" <> Ecto.UUID.generate())
  end

  defp request(input \\ "Create a session title"),
    do: %{"input" => input, "generation_id" => @generation_id}

  defp native_path(:openai_chat_completions), do: "/prefix/v1/chat/completions"
  defp native_path(:openai_responses), do: "/prefix/v1/responses"
  defp native_path(:anthropic_messages), do: "/prefix/v1/messages"

  defp native_response(:openai_chat_completions, text) do
    %{
      id: "chat-title",
      model: "gpt-6-luna",
      choices: [%{index: 0, message: %{role: "assistant", content: text}, finish_reason: "stop"}],
      usage: %{prompt_tokens: 11, completion_tokens: 4, total_tokens: 15}
    }
  end

  defp native_response(:openai_responses, text) do
    %{
      id: "resp-title",
      model: "gpt-6-luna",
      status: "completed",
      output: [
        %{
          type: "message",
          id: "msg-title",
          role: "assistant",
          status: "completed",
          content: [%{type: "output_text", text: text}]
        }
      ],
      usage: %{input_tokens: 11, output_tokens: 4, total_tokens: 15}
    }
  end

  defp native_response(:anthropic_messages, text) do
    %{
      id: "msg-title",
      model: "gpt-6-luna",
      type: "message",
      role: "assistant",
      content: [%{type: "text", text: text}],
      stop_reason: "end_turn",
      usage: %{input_tokens: 11, output_tokens: 4}
    }
  end
end
