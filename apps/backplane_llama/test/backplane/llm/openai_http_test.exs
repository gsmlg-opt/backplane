defmodule Backplane.LLM.OpenAI.HTTPTest do
  use BackplaneLlama.DataCase, async: false
  import Plug.Conn
  import Plug.Test
  alias Backplane.LLM.{Provider, ProviderApi, ProxyPlug}
  alias Backplane.LLM.OpenAI.{Request, Service}
  alias Backplane.Settings.Credentials

  setup do
    {:ok, _, token} =
      Backplane.Clients.issue_client(%{
        name: "openai-http-client",
        scopes: ["llm::invoke"],
        active: true
      })

    {:ok, _} = Credentials.store("openai-http-key", "native-upstream-key", "llm")
    %{token: token}
  end

  test "Decisions preserves request fields, upstream answers, errors and credential isolation", %{
    token: token
  } do
    server =
      BackplaneLlama.Test.HTTPServer.open("POST", "/v1/decisions", fn upstream ->
        {:ok, body, upstream} = read_body(upstream)

        assert Formata.JSON.decode!(body) == %{
                 "model" => "gpt-6-luna",
                 "input" => "sample",
                 "questions" => [%{"type" => "predicate", "instructions" => "Is it safe?"}],
                 "future_field" => true
               }

        assert get_req_header(upstream, "authorization") == ["Bearer native-upstream-key"]
        assert get_req_header(upstream, "cookie") == []
        assert get_req_header(upstream, "x-api-key") == []
        assert get_req_header(upstream, "api-key") == []

        upstream
        |> put_resp_header("retry-after", "3")
        |> put_resp_content_type("application/json")
        |> send_resp(429, ~s({"error":{"code":"quota_exceeded","native":true}}))
      end)

    configure(:decisions, "gpt-6-luna", server.port)

    result =
      request(
        token,
        "/v1/decisions",
        Formata.JSON.encode!(%{
          model: "native-openai/gpt-6-luna",
          input: "sample",
          questions: [%{type: "predicate", instructions: "Is it safe?"}],
          future_field: true
        })
      )

    assert result.status == 429
    assert result.resp_body == ~s({"error":{"code":"quota_exceeded","native":true}})
    assert get_resp_header(result, "retry-after") == ["3"]
  end

  test "native APIs honor environment proxy policy and NO_PROXY", %{token: token} do
    proxy_vars = ~w(HTTP_PROXY http_proxy ALL_PROXY all_proxy NO_PROXY no_proxy)
    previous = Map.new(proxy_vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    Enum.each(~w(HTTP_PROXY http_proxy ALL_PROXY all_proxy), fn name ->
      System.put_env(name, "http://127.0.0.1:1")
    end)

    Enum.each(~w(NO_PROXY no_proxy), &System.delete_env/1)

    server =
      BackplaneLlama.Test.HTTPServer.open("POST", "/v1/decisions", fn upstream ->
        upstream
        |> put_resp_content_type("application/json")
        |> send_resp(200, ~s({"answers":[]}))
      end)

    configure(:decisions, "gpt-6-luna", server.port)
    body = Formata.JSON.encode!(%{model: "native-openai/gpt-6-luna", input: "sample"})

    assert request(token, "/v1/decisions", body).status == 502
    System.put_env("NO_PROXY", "localhost")
    assert request(token, "/v1/decisions", body).status == 200
  end

  test "image edits retain binary uploads and repeated fields in multipart", %{token: token} do
    boundary = "openai-image-boundary"

    body =
      multipart(boundary, [
        {"model", nil, "native-openai/image-model"},
        {"image[]", "one.png", <<137, 80, 78, 71, 0, 255>>},
        {"image[]", "two.png", <<0, 1, 2, 3>>},
        {"include[]", nil, "alpha"},
        {"include[]", nil, "beta"},
        {"prompt", nil, "edit"}
      ])

    server =
      BackplaneLlama.Test.HTTPServer.open("POST", "/v1/images/edits", fn upstream ->
        {:ok, received, upstream} = read_body(upstream)
        assert received == String.replace(body, "native-openai/image-model", "image-model")

        upstream
        |> put_resp_content_type("application/json")
        |> send_resp(200, ~s({"data":[{"b64_json":"YWJj"}]}))
      end)

    configure(:images, "image-model", server.port)
    result = request(token, "/v1/images/edits", body, "multipart/form-data; boundary=#{boundary}")
    assert result.status == 200
    assert result.resp_body == ~s({"data":[{"b64_json":"YWJj"}]} ) |> String.trim()
  end

  test "native speech bypasses MiniMax validation and returns unchanged binary", %{token: token} do
    previous = Backplane.Audio.Config.enabled?()
    :ok = Backplane.Audio.Config.set_enabled(false)
    on_exit(fn -> Backplane.Audio.Config.set_enabled(previous) end)
    bytes = <<0, 255, 1, 128, 17>>

    server =
      BackplaneLlama.Test.HTTPServer.open("POST", "/v1/audio/speech", fn upstream ->
        {:ok, body, upstream} = read_body(upstream)
        assert Formata.JSON.decode!(body)["instructions"] == "Read warmly"
        upstream |> put_resp_content_type("audio/mpeg") |> send_resp(200, bytes)
      end)

    configure(:speech, "native-tts", server.port)

    result =
      request(
        token,
        "/v1/audio/speech",
        Formata.JSON.encode!(%{
          model: "native-openai/native-tts",
          input: "Hello",
          voice: "coral",
          instructions: "Read warmly"
        })
      )

    assert result.status == 200
    assert result.resp_body == bytes
    assert get_resp_header(result, "content-type") == ["audio/mpeg; charset=utf-8"]
  end

  test "native configuration preserves the bounded legacy MiniMax parsing path" do
    configure(:speech, "native-tts", 1)

    body =
      Formata.JSON.encode!(%{
        model: "legacy-minimax/speech-model",
        input: "Hello",
        voice: "default"
      })

    parsed =
      conn(:post, "/v1/audio/speech", body)
      |> put_req_header("content-type", "application/json")
      |> Backplane.LLM.OpenAI.Dispatch.call([])

    assert parsed.private.audio_already_parsed
    assert is_pid(parsed.private.audio_session)

    assert {:ok, %{model: "legacy-minimax/speech-model"}} =
             Backplane.Audio.Request.speech(parsed.body_params)

    Backplane.Audio.AccessLifecycle.finish(parsed.private.audio_observer, :cancelled, nil)
    Backplane.Audio.Media.Session.release(parsed.private.audio_session)

    too_large =
      Formata.JSON.encode!(%{
        model: "legacy-minimax/speech-model",
        input: String.duplicate("x", 65_536),
        voice: "default"
      })

    rejected =
      conn(:post, "/v1/audio/speech", too_large)
      |> put_req_header("content-type", "application/json")
      |> Backplane.LLM.OpenAI.Dispatch.call([])

    assert rejected.status == 413
    refute rejected.private[:audio_session]
  end

  test "native transcription preserves streamed multipart options and SSE bytes", %{token: token} do
    body =
      multipart("asr-boundary", [
        {"file", "audio.wav", "RIFF sample"},
        {"model", nil, "native-openai/gpt-transcribe"},
        {"stream", nil, "true"},
        {"include[]", nil, "logprobs"},
        {"include[]", nil, "future"}
      ])

    sse =
      "event: transcript.text.delta\ndata: {\"delta\":\"hello\"}\n\nevent: transcript.text.done\ndata: {\"text\":\"hello\"}\n\n"

    server =
      BackplaneLlama.Test.HTTPServer.open("POST", "/v1/audio/transcriptions", fn upstream ->
        {:ok, received, upstream} = read_body(upstream)
        assert received == String.replace(body, "native-openai/gpt-transcribe", "gpt-transcribe")
        upstream = upstream |> put_resp_content_type("text/event-stream") |> send_chunked(200)
        {:ok, upstream} = chunk(upstream, sse)
        upstream
      end)

    configure(:transcription, "gpt-transcribe", server.port)

    result =
      request(
        token,
        "/v1/audio/transcriptions",
        body,
        "multipart/form-data; boundary=asr-boundary"
      )

    assert result.status == 200
    assert result.resp_body == sse
  end

  test "authentication runs before native upload parsing" do
    result =
      conn(:post, "/v1/images/edits", "malformed")
      |> put_req_header("content-type", "multipart/form-data")
      |> ProxyPlug.call([])

    assert result.status == 401
  end

  test "Live WebRTC setup rewrites the session model and preserves the SDP and delegation", %{
    token: token
  } do
    session = %{
      "model" => "native-openai/gpt-live-1.1",
      "delegation" => %{"type" => "responses", "responses" => %{"model" => "worker-model"}}
    }

    transport = %{"type" => "webrtc", "sdp" => "v=0\r\na=sendrecv\r\n"}
    body = %{"session" => session, "transport" => transport}
    answer = ~s({"session":{"id":"live_123"},"transport":{"type":"webrtc","sdp":"answer"}})

    server =
      BackplaneLlama.Test.HTTPServer.open("POST", "/v1/live/sessions", fn upstream ->
        {:ok, received, upstream} = read_body(upstream)

        assert Formata.JSON.decode!(received) ==
                 put_in(body, ["session", "model"], "gpt-live-1.1")

        assert get_req_header(upstream, "authorization") == ["Bearer native-upstream-key"]
        assert get_req_header(upstream, "cookie") == []
        assert get_req_header(upstream, "api-key") == []
        assert get_req_header(upstream, "x-backplane-diagnostics-origin-token") == []
        assert get_req_header(upstream, "openai-safety-identifier") == ["hashed-user"]

        upstream = upstream |> put_resp_content_type("application/json") |> send_chunked(201)
        {:ok, upstream} = chunk(upstream, answer)
        upstream
      end)

    configure(:live, "gpt-live-1.1", server.port)

    result =
      conn(:post, "/v1/live/sessions", Formata.JSON.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("api-key", "private-client-key")
      |> put_req_header("cookie", "private-client-cookie")
      |> put_req_header("x-backplane-diagnostics-origin-token", "internal-token")
      |> put_req_header("openai-safety-identifier", "hashed-user")
      |> ProxyPlug.call([])

    assert result.status == 201
    assert result.resp_body == answer
  end

  test "Live WebRTC enforces the response budget for chunked signaling answers", %{token: token} do
    path = "/v1/live/sessions"

    server =
      BackplaneLlama.Test.HTTPServer.open("POST", path, fn upstream ->
        upstream = upstream |> put_resp_content_type("application/json") |> send_chunked(201)
        {:ok, upstream} = chunk(upstream, String.duplicate("x", 33))
        upstream
      end)

    service = configure(:live, "voice", server.port)
    {:ok, _} = Service.update(service, %{max_response_bytes: 32})

    body =
      Formata.JSON.encode!(%{
        session: %{model: "voice"},
        transport: %{type: "webrtc", sdp: "v=0"}
      })

    result = request(token, path, body)
    assert result.status == 502
    assert result.private[:relayixir_proxy_error] == :response_too_large
  end

  test "Live WebRTC creation requires an independent route, session model and WebRTC offer", %{
    token: token
  } do
    path = "/v1/live/sessions"

    body = %{
      "session" => %{"model" => "voice"},
      "transport" => %{"type" => "webrtc", "sdp" => "v=0"}
    }

    realtime = configure(:realtime, "voice", 1)
    assert request(token, path, Formata.JSON.encode!(body)).status == 404

    {:ok, _} =
      Service.create(%{
        provider_id: realtime.provider_id,
        kind: :live,
        models: ["voice"],
        default_model: "voice"
      })

    assert conn(:post, path, "invalid") |> ProxyPlug.call([]) |> Map.fetch!(:status) == 401
    assert request(token, path, "v=0", "application/sdp").status == 415
    assert request(token, path <> "?model=other", Formata.JSON.encode!(body)).status == 400

    assert request(token, path, Formata.JSON.encode!(put_in(body, ["session", "model"], "other"))).status ==
             404

    for invalid <- [
          Map.put(body, "session", %{}),
          put_in(body, ["session", "model"], " "),
          put_in(body, ["session", "model"], " voice "),
          Map.put(body, "transport", %{"type" => "sip", "destination" => "+12025550100"}),
          Map.put(body, "transport", %{"type" => "webrtc"})
        ] do
      assert request(token, path, Formata.JSON.encode!(invalid)).status == 400
    end
  end

  test "Realtime client secrets preserve nested session options and returned ephemeral credentials",
       %{token: token} do
    server =
      BackplaneLlama.Test.HTTPServer.open("POST", "/v1/realtime/client_secrets", fn upstream ->
        {:ok, body, upstream} = read_body(upstream)

        assert Formata.JSON.decode!(body) == %{
                 "session" => %{
                   "type" => "realtime",
                   "model" => "native-voice",
                   "instructions" => "Hello"
                 },
                 "expires_after" => %{"anchor" => "created_at", "seconds" => 60}
               }

        assert get_req_header(upstream, "authorization") == ["Bearer native-upstream-key"]

        upstream
        |> put_resp_content_type("application/json")
        |> send_resp(200, ~s({"value":"ephemeral-fixture","expires_at":1234}))
      end)

    configure(:realtime, "native-voice", server.port)

    result =
      request(
        token,
        "/v1/realtime/client_secrets",
        Formata.JSON.encode!(%{
          session: %{type: "realtime", model: "native-openai/native-voice", instructions: "Hello"},
          expires_after: %{anchor: "created_at", seconds: 60}
        })
      )

    assert result.status == 200
    assert result.resp_body == ~s({"value":"ephemeral-fixture","expires_at":1234})
  end

  test "Realtime unified calls preserve SDP multipart and upstream Location", %{token: token} do
    owner = self()

    body =
      multipart("realtime-calls", [
        {"sdp", nil, "v=0\r\na=sendrecv"},
        {"session", nil,
         Formata.JSON.encode!(%{
           type: "realtime",
           model: "native-openai/native-voice",
           instructions: "Hello"
         })}
      ])

    server =
      BackplaneLlama.Test.HTTPServer.open("POST", "/v1/realtime/calls", fn upstream ->
        {:ok, received, upstream} = read_body(upstream)
        send(owner, {:received_call, received})

        upstream
        |> put_resp_header("location", "https://api.openai.com/v1/realtime/calls/call_fixture")
        |> put_resp_content_type("application/sdp")
        |> send_resp(201, "v=0\r\na=recvonly")
      end)

    configure(:realtime, "native-voice", server.port)

    result =
      request(token, "/v1/realtime/calls", body, "multipart/form-data; boundary=realtime-calls")

    assert result.status == 201
    assert_receive {:received_call, received}

    [sdp_part, session_part] =
      :binary.split(received, "Content-Disposition: form-data; name=\"session\"\r\n\r\n")

    assert sdp_part ==
             "--realtime-calls\r\nContent-Disposition: form-data; name=\"sdp\"\r\n\r\nv=0\r\na=sendrecv\r\n--realtime-calls\r\n"

    [session, ""] = :binary.split(session_part, "\r\n--realtime-calls--\r\n")

    assert Formata.JSON.decode!(session) == %{
             "type" => "realtime",
             "model" => "native-voice",
             "instructions" => "Hello"
           }

    assert result.resp_body == "v=0\r\na=recvonly"

    assert get_resp_header(result, "location") == [
             "https://api.openai.com/v1/realtime/calls/call_fixture"
           ]
  end

  test "Realtime HTTP setup still enforces the independent HTTP request body limit", %{
    token: token
  } do
    service = configure(:realtime, "native-voice", 1)
    assert {:ok, _} = Service.update(service, %{max_request_bytes: 32})

    result =
      request(
        token,
        "/v1/realtime/client_secrets",
        Formata.JSON.encode!(%{
          session: %{
            type: "realtime",
            model: "native-openai/native-voice",
            instructions: String.duplicate("x", 100)
          }
        })
      )

    assert result.status == 413
    assert get_resp_header(result, "x-should-retry") == ["false"]
  end

  test "configured request limits fail without submitting upstream", %{token: token} do
    service = configure(:decisions, "gpt-6-luna", 1)
    {:ok, _} = Service.update(service, %{max_request_bytes: 32})

    result =
      request(
        token,
        "/v1/decisions",
        Formata.JSON.encode!(%{
          model: "native-openai/gpt-6-luna",
          input: String.duplicate("x", 100)
        })
      )

    assert result.status == 413
    assert get_resp_header(result, "x-should-retry") == ["false"]
  end

  test "multipart duplicate routing models are rejected" do
    body = multipart("duplicate", [{"model", nil, "one"}, {"model", nil, "two"}])
    assert {:ok, parsed} = Request.parse(body, ["multipart/form-data; boundary=duplicate"])
    assert {:error, :duplicate_model} = Request.model(parsed, :images)
  end

  test "native Embeddings configuration works without a conversation model catalog", %{
    token: token
  } do
    server =
      BackplaneLlama.Test.HTTPServer.open("POST", "/v1/embeddings", fn upstream ->
        {:ok, body, upstream} = read_body(upstream)

        assert Formata.JSON.decode!(body) == %{
                 "model" => "new-embedding-model",
                 "input" => ["one", "two"],
                 "dimensions" => 256,
                 "encoding_format" => "base64"
               }

        assert get_req_header(upstream, "authorization") == ["Bearer native-upstream-key"]
        assert get_req_header(upstream, "api-key") == []

        upstream
        |> put_resp_content_type("application/json")
        |> send_resp(200, ~s({"data":[],"usage":{"prompt_tokens":2,"total_tokens":2}}))
      end)

    {:ok, provider} =
      Provider.create(%{name: "platform", preset_key: "openai", credential: "openai-http-key"})

    {:ok, _} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "http://localhost:#{server.port}/v1"
      })

    assert {:ok, _} = Service.create(%{provider_id: provider.id, kind: :embeddings})
    assert [] = Backplane.LLM.ProviderModel.list_for_provider(provider.id)

    result =
      request(
        token,
        "/v1/embeddings",
        Formata.JSON.encode!(%{
          model: "platform/new-embedding-model",
          input: ["one", "two"],
          dimensions: 256,
          encoding_format: "base64"
        })
      )

    assert result.status == 200
    assert Formata.JSON.decode!(result.resp_body)["usage"]["total_tokens"] == 2
  end

  test "image generation and editing have independent API switches", %{token: token} do
    server =
      BackplaneLlama.Test.HTTPServer.open("POST", "/v1/images/edits", fn upstream ->
        {:ok, body, upstream} = read_body(upstream)
        assert Formata.JSON.decode!(body)["model"] == "new-image-model"
        upstream |> put_resp_content_type("application/json") |> send_resp(200, ~s({"data":[]}))
      end)

    {:ok, provider} = Provider.create(%{name: "platform", credential: "openai-http-key"})

    {:ok, _} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "http://localhost:#{server.port}/v1"
      })

    assert {:ok, _} =
             Service.create(%{
               provider_id: provider.id,
               kind: :images,
               image_generation_enabled: false,
               image_edit_enabled: true
             })

    body = Formata.JSON.encode!(%{model: "platform/new-image-model", prompt: "edit"})
    assert request(token, "/v1/images/generations", body).status == 404
    assert request(token, "/v1/images/edits", body).status == 200
  end

  defp configure(kind, model, port) do
    {:ok, provider} = Provider.create(%{name: "native-openai", credential: "openai-http-key"})

    {:ok, _} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "http://localhost:#{port}/v1"
      })

    {:ok, service} =
      Service.create(%{provider_id: provider.id, kind: kind, models: [model], enabled: true})

    service
  end

  defp request(token, path, body, type \\ "application/json") do
    conn(:post, path, body)
    |> put_req_header("content-type", type)
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("cookie", "private-client-cookie")
    |> put_req_header("api-key", "private-client-key")
    |> ProxyPlug.call([])
  end

  defp multipart(boundary, parts) do
    [
      Enum.map(parts, fn {name, filename, data} ->
        disposition =
          "Content-Disposition: form-data; name=\"#{name}\"" <>
            if(filename, do: "; filename=\"#{filename}\"", else: "")

        ["--", boundary, "\r\n", disposition, "\r\n\r\n", data, "\r\n"]
      end),
      "--",
      boundary,
      "--\r\n"
    ]
    |> IO.iodata_to_binary()
  end
end
