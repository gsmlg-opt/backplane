defmodule Backplane.LLM.Images.BackendTest do
  use BackplaneLlama.DataCase, async: false
  import Plug.Conn

  alias Backplane.LLM.{Provider, ProviderApi}
  alias Backplane.LLM.Images.Backend
  alias Backplane.LLM.OpenAI.Service
  alias Backplane.{OutboundProxies, Settings}
  alias Backplane.Settings.{Credentials, OAuthRefresher}
  alias BackplaneLlama.Test.HTTPServer

  @model "gpt-image-2"
  @args %{"model" => @model, "prompt" => "paint a heron"}
  @empty %{target: nil, mask: nil, references: []}
  @image Base.decode64!(
           "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg=="
         )

  setup do
    restore_env(
      ~w(HTTP_PROXY http_proxy HTTPS_PROXY https_proxy ALL_PROXY all_proxy NO_PROXY no_proxy)
    )

    System.put_env("NO_PROXY", "*")
    :ok
  end

  test "Platform request returns decoded bytes with upstream usage and safe correlation fields" do
    server =
      HTTPServer.open("POST", "/v1/images/generations", fn conn ->
        {:ok, body, conn} = read_body(conn)

        assert Formata.JSON.decode!(body) ==
                 Map.merge(@args, %{"n" => 1, "output_format" => "png"})

        assert get_req_header(conn, "authorization") == ["Bearer platform-test-key"]

        respond(conn, 200, %{
          data: [
            %{
              b64_json: Base.encode64(@image),
              generation_id: "gen-1",
              image_metadata: %{width: 1}
            }
          ],
          usage: %{total_tokens: 8, input_tokens_details: %{image_tokens: 3}, prompt: "private"},
          output_format: "png"
        })
      end)

    configure("platform", server.port)
    args = Map.put(@args, "output_format", "png")

    assert {:ok,
            %{
              bytes: @image,
              declared_mime: "image/png",
              usage: usage,
              generation_id: "gen-1",
              request_id: "local-request",
              image_metadata: %{"width" => 1}
            }} =
             submit(:generate, args)

    assert usage == %{"total_tokens" => 8, "input_tokens_details" => %{"image_tokens" => 3}}
  end

  test "Codex static generation uses the pinned JSON and current OAuth header shape" do
    server =
      HTTPServer.open("POST", "/backend-api/codex/images/generations", fn conn ->
        assert get_req_header(conn, "authorization") == ["Bearer codex-test-access"]
        assert get_req_header(conn, "chatgpt-account-id") == ["account-fixture"]
        assert get_req_header(conn, "originator") == ["codex_cli_rs"]
        assert get_req_header(conn, "x-api-key") == []
        {:ok, body, conn} = read_body(conn)

        assert Formata.JSON.decode!(body) ==
                 Map.merge(@args, %{
                   "size" => "auto",
                   "quality" => "auto",
                   "background" => "opaque"
                 })

        conn
        |> put_resp_header("x-codex-imagegen-request-id", "codex-req-1")
        |> respond(200, %{created: 1, data: [%{b64_json: Base.encode64(@image)}]})
      end)

    {provider, _api, _service} = configure("codex", server.port)
    args = Map.merge(@args, %{"size" => "auto", "quality" => "auto", "background" => "opaque"})

    assert {:ok, %{bytes: @image, usage: nil, request_id: "codex-req-1"}} =
             submit(:generate, args)

    assert Service.eligible_provider?(provider, :images)
    refute Service.eligible_provider?(provider, :speech)

    assert {:error, :model_unavailable} =
             Service.resolve(:images, "codex/#{@model}", :image_generation)

    assert {:error, _} = Service.create(%{provider_id: provider.id, kind: :speech})

    assert {:error, :capability_unsupported} =
             Backend.resolve(:generate, Map.put(args, "output_format", "jpeg"))

    assert {:error, :capability_unsupported} =
             Backend.resolve(:edit, Map.put(args, "mask_asset_id", Ecto.UUID.generate()))
  end

  for backend <- ["platform", "codex"] do
    @backend backend
    test "#{backend} edit sends the target first and uses ordered references and role labels" do
      path = if @backend == "codex", do: "/backend-api/codex", else: "/v1"
      media = %{width: 1, height: 1, mime_type: "image/png", bytes: @image}
      mask = Map.merge(media, %{has_alpha: true, has_transparency: true})

      inputs = %{
        target: media,
        references: [%{role: "style", media: %{media | bytes: "style pixels"}}],
        mask: if(@backend == "platform", do: mask)
      }

      server =
        HTTPServer.open("POST", path <> "/images/edits", fn conn ->
          {:ok, body, conn} = read_body(conn)
          params = Formata.JSON.decode!(body)

          assert params["images"] == [
                   %{"image_url" => inline(@image)},
                   %{"image_url" => inline("style pixels")}
                 ]

          assert params["prompt"] =~ "Image 1: edit target\nImage 2: style reference"

          if @backend == "platform",
            do: assert(params["mask"] == %{"image_url" => inline(@image)}),
            else: refute(Map.has_key?(params, "mask"))

          respond(conn, 200, %{data: [%{b64_json: Base.encode64(@image)}]})
        end)

      configure(@backend, server.port)

      args =
        Map.put(@args, "reference_images", [
          %{"asset_id" => Ecto.UUID.generate(), "role" => "style"}
        ])

      assert {:ok, %{bytes: @image}} = submit(:edit, args, inputs)
    end
  end

  test "pinned route is independent of default selection and rechecks provider authorization" do
    {provider, _, service} = configure("platform", 1234)
    _codex = configure("codex", 1235)
    args = Map.delete(@args, "model")
    assert {:error, :ambiguous_model} = Backend.resolve(:generate, @args)

    assert {:error, :model_unavailable} =
             Backend.resolve(:generate, Map.put(@args, "model", "missing/#{@model}"))

    key = "image.default_generate_service"
    prior = Settings.get(key)
    on_exit(fn -> Settings.set(key, prior) end)
    :ok = Settings.set(key, service.id)
    assert {:ok, %{"backend" => "platform"} = snapshot} = Backend.resolve(:generate, args)
    :ok = Settings.set(key, nil)
    assert {:ok, _prepared} = Backend.prepare(snapshot, :generate, args, @empty)
    {:ok, _} = Provider.update(provider, %{enabled: false})
    assert {:error, :model_unavailable} = Backend.prepare(snapshot, :generate, args, @empty)
  end

  test "generation with references checks edit enablement before submitting" do
    {_, _, service} = configure("platform", 1234)
    {:ok, _} = Service.update(service, %{image_edit_enabled: false})
    refs = [%{"role" => "content", "asset_id" => Ecto.UUID.generate()}]

    assert {:error, :capability_unsupported} =
             Backend.resolve(:generate, Map.put(@args, "reference_images", refs))
  end

  test "mask dimensions, alpha and transparency are checked before a request can be prepared" do
    configure("platform", 1234)
    args = Map.put(@args, "mask_asset_id", Ecto.UUID.generate())
    {:ok, snapshot} = Backend.resolve(:edit, args)
    target = %{width: 2, height: 2, bytes: @image, mime_type: "image/png"}

    for mask <- [
          Map.merge(target, %{height: 1, has_alpha: true, has_transparency: true}),
          Map.merge(target, %{has_alpha: true, has_transparency: false}),
          Map.merge(target, %{mime_type: "image/jpeg", has_alpha: false, has_transparency: false})
        ] do
      assert {:error, :invalid_image} =
               Backend.prepare(snapshot, :edit, args, %{@empty | target: target, mask: mask})
    end
  end

  for {status, code} <- [
        {500, :upstream_error},
        {403, :upstream_unauthorized},
        {429, :rate_limited},
        {200, :invalid_image},
        {307, :upstream_error}
      ] do
    @status status
    @code code
    test "response #{@status} produces #{@code} after exactly one HTTP request" do
      server =
        HTTPServer.open("POST", "/v1/images/generations", fn conn ->
          conn
          |> put_resp_header("location", "/redirect")
          |> respond(@status, %{data: [%{b64_json: "?"}]})
        end)

      configure("platform", server.port)
      assert {:error, @code, :response_received, "local-request"} = submit(:generate, @args)
    end
  end

  test "an accepted POST followed by disconnect is never repeated or sent to another provider" do
    owner = self()

    other =
      HTTPServer.open_any(fn conn ->
        send(owner, :wrong_backend_called)
        respond(conn, 200, %{data: [%{b64_json: Base.encode64(@image)}]})
      end)

    configure("codex", other.port)

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, {_, port}} = :inet.sockname(listener)
    configure("platform", port)

    peer =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        received = receive_through(socket, "", "paint a heron")
        :ok = :gen_tcp.close(socket)
        received
      end)

    args = Map.put(@args, "model", "platform/#{@model}")
    assert {:error, :unknown_outcome, :may_have_been_sent, nil} = submit(:generate, args)
    assert Task.await(peer) =~ "POST /v1/images/generations HTTP/"
    assert {:error, :timeout} = :gen_tcp.accept(listener, 50)
    refute_received :wrong_backend_called
  end

  test "an upstream that receives a request and exceeds its deadline gets only one POST" do
    owner = self()

    server =
      HTTPServer.open_any(fn conn ->
        {:ok, _body, conn} = read_body(conn)
        send(owner, {:accepted, self()})

        receive do
          :finish -> respond(conn, 200, %{data: [%{b64_json: Base.encode64(@image)}]})
        after
          2_000 -> respond(conn, 500, %{})
        end
      end)

    {_, _, service} = configure("platform", server.port)
    {:ok, _} = Service.update(service, %{request_timeout_ms: 1000})

    assert {:error, :execution_timeout, :may_have_been_sent, nil} = submit(:generate, @args)
    assert_received {:accepted, peer}
    send(peer, :finish)
    refute_received {:accepted, _}
  end

  test "encoded output is size checked before parsing invalid Base64" do
    server =
      HTTPServer.open("POST", "/v1/images/generations", fn conn ->
        respond(conn, 200, %{data: [%{b64_json: String.duplicate("?", 1000)}]})
      end)

    configure("platform", server.port)
    key = "image.output_max_bytes"
    old = Settings.get(key)
    on_exit(fn -> Settings.set(key, old) end)
    :ok = Settings.set(key, 32)

    assert {:error, :payload_too_large, :response_received, "local-request"} =
             submit(:generate, @args)
  end

  test "native HTTP explicitly rejects a named Codex route without a Platform fallback" do
    owner = self()

    server =
      HTTPServer.open_any(fn conn ->
        send(owner, :unexpected_post)
        respond(conn, 500, %{})
      end)

    configure("codex", server.port)
    configure("platform", server.port)

    {:ok, _, token} =
      Backplane.Clients.issue_client(%{
        name: "native-image-test",
        scopes: ["llm::invoke"],
        active: true
      })

    body = Formata.JSON.encode!(Map.put(@args, "model", "codex/#{@model}"))

    result =
      Plug.Test.conn(:post, "/v1/images/generations", body)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer #{token}")
      |> Backplane.LLM.ProxyPlug.call([])

    assert result.status == 404
    assert Formata.JSON.decode!(result.resp_body)["error"]["code"] == "model_unavailable"
    refute_received :unexpected_post
  end

  defp receive_through(socket, received, marker) do
    if String.contains?(received, marker) do
      received
    else
      {:ok, more} = :gen_tcp.recv(socket, 0, 2_000)
      receive_through(socket, received <> more, marker)
    end
  end

  test "Codex OAuth refresh is pre-submission and a rejection never sends the image request" do
    owner = self()

    refresh =
      HTTPServer.open("POST", "/token", fn conn ->
        respond(conn, 400, %{error: "invalid_grant"})
      end)

    server =
      HTTPServer.open_any(fn conn ->
        send(owner, :image_post)
        respond(conn, 500, %{})
      end)

    configure("codex", server.port)
    set_codex_token(System.system_time(:millisecond) - 1000)
    token_endpoint(refresh.port)

    assert {:error, :credential_unavailable} = submit(:generate, @args)
    refute_received :image_post
  end

  test "disabling a route during OAuth refresh prevents the image POST" do
    owner = self()

    refresh =
      HTTPServer.open("POST", "/token", fn conn ->
        send(owner, {:refresh_started, self()})

        receive do
          :finish ->
            respond(conn, 200, %{
              access_token: "fresh-image-token",
              refresh_token: "fresh-refresh",
              expires_in: 3600,
              token_type: "Bearer"
            })
        after
          3000 -> raise "test did not release refresh"
        end
      end)

    server =
      HTTPServer.open_any(fn conn ->
        send(owner, :image_post)
        respond(conn, 500, %{})
      end)

    {provider, _, _} = configure("codex", server.port)
    set_codex_token(System.system_time(:millisecond) - 1000)
    token_endpoint(refresh.port)
    task = Task.async(fn -> submit(:generate, @args) end)
    assert_receive {:refresh_started, pid}, 2000
    {:ok, _} = Provider.update(provider, %{enabled: false})
    send(pid, :finish)
    assert {:error, :model_unavailable} = Task.await(task)
    refute_received :image_post
  end

  defp token_endpoint(port) do
    previous = Application.get_env(:backplane, OAuthRefresher, [])

    Application.put_env(:backplane, OAuthRefresher,
      openai_token_url: "http://127.0.0.1:#{port}/token"
    )

    on_exit(fn -> Application.put_env(:backplane, OAuthRefresher, previous) end)
  end

  test "configured proxy overrides environment bypass and a failed connection never falls back to direct" do
    server =
      HTTPServer.open("POST", "/v1/images/generations", fn conn ->
        respond(conn, 200, %{data: [%{b64_json: Base.encode64(@image)}]})
      end)

    {provider, _, _} = configure("platform", server.port)

    {:ok, proxy} =
      OutboundProxies.save(%OutboundProxies{}, %{name: "fixture", url: "http://127.0.0.1:1"})

    {:ok, proxied} = Provider.update(provider, %{outbound_proxy_id: proxy.id})
    assert {:error, :unknown_outcome, :may_have_been_sent, nil} = submit(:generate, @args)
    {:ok, _} = Provider.update(proxied, %{outbound_proxy_id: nil})
    System.put_env("HTTP_PROXY", "http://127.0.0.1:1")
    System.put_env("NO_PROXY", "other.invalid")
    assert {:error, :unknown_outcome, :may_have_been_sent, nil} = submit(:generate, @args)
    System.put_env("NO_PROXY", "127.0.0.1")
    assert {:ok, %{bytes: @image}} = submit(:generate, @args)
  end

  test "Codex setup refuses the Platform host and queued work cannot change its connection" do
    {provider, api, _} = configure("codex", 1234)
    {:ok, snapshot} = Backend.resolve(:generate, @args)
    {:ok, api} = ProviderApi.update(api, %{base_url: "http://localhost:1235/new-base"})
    assert {:error, :model_unavailable} = Backend.prepare(snapshot, :generate, @args, @empty)
    {:ok, _} = ProviderApi.update(api, %{base_url: "https://api.openai.com/v1"})
    refute Service.eligible_provider?(provider, :images)
    refute Backend.available?(:generate)
  end

  defp configure(backend, port) do
    {name, preset, base} =
      case backend do
        "platform" ->
          {:ok, _} = Credentials.store("image-platform-fixture", "platform-test-key", "llm")
          {"image-platform-fixture", nil, "/v1"}

        "codex" ->
          set_codex_token(System.system_time(:millisecond) + 3_600_000)
          {"image-codex-fixture", "openai-codex", "/backend-api/codex"}
      end

    {:ok, provider} = Provider.create(%{name: backend, preset_key: preset, credential: name})

    {:ok, api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "http://127.0.0.1:#{port}#{base}"
      })

    {:ok, service} =
      Service.create(%{provider_id: provider.id, kind: :images, default_model: @model})

    {provider, api, service}
  end

  defp set_codex_token(expiry) do
    {:ok, _} =
      Credentials.store_device_token(
        "image-codex-fixture",
        "openai_oauth",
        %{
          "type" => "codex_device_oauth",
          "auth_mode" => "chatgpt",
          "access_token" => "codex-test-access",
          "refresh_token" => "test-refresh",
          "expires_at" => expiry
        },
        %{"account_id" => "account-fixture"}
      )
  end

  defp submit(action, args, inputs \\ @empty) do
    with {:ok, snapshot} <- Backend.resolve(action, args),
         {:ok, prepared} <- Backend.prepare(snapshot, action, args, inputs) do
      Backend.execute(prepared)
    end
  end

  defp respond(conn, status, body) do
    conn
    |> put_resp_header("x-request-id", "local-request")
    |> put_resp_content_type("application/json")
    |> send_resp(status, Formata.JSON.encode!(body))
  end

  defp inline(bytes), do: "data:image/png;base64," <> Base.encode64(bytes)

  defp restore_env(names) do
    prior = Map.new(names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(prior, fn {k, v} -> if v, do: System.put_env(k, v), else: System.delete_env(k) end)
    end)
  end
end
