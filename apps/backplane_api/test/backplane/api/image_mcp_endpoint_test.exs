defmodule Backplane.Api.ImageMcpEndpointTest do
  use Backplane.Api.DataCase, async: false

  alias Backplane.{Clients, Endpoints, HTTPClient, Settings}
  alias Backplane.LLM.{Provider, ProviderApi}
  alias Backplane.LLM.Images.{Asset, Worker}
  alias Backplane.LLM.OpenAI.Service
  alias Backplane.Registry.ToolRegistry
  alias Backplane.Services.Image

  @moduletag :tmp_dir
  @moduletag timeout: 120_000
  @model "gpt-image-1"
  @modern "2026-07-28"
  @blue Base.decode64!(
          "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAGCAIAAABxZ0isAAAAEElEQVR4nGNgYPiPAw2gBADTeS/R6fwvzgAAAABJRU5ErkJggg=="
        )
  @red Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAGCAIAAABxZ0isAAAAEklEQVR4nGP4z8CAFWEXpZMEADMoL9HswQX5AAAAAElFTkSuQmCC"
       )

  defmodule Upstream do
    import Plug.Conn
    def init(opts), do: opts

    def call(conn, owner) do
      {:ok, body, conn} = read_body(conn)

      send(
        owner,
        {:upstream, self(), conn.request_path, get_req_header(conn, "authorization"),
         Formata.JSON.decode!(body)}
      )

      receive do
        {:finish, bytes} ->
          conn
          |> put_resp_header("x-request-id", "fixture-request")
          |> put_resp_content_type("application/json")
          |> send_resp(200, Formata.JSON.encode!(%{data: [%{b64_json: Base.encode64(bytes)}]}))
      after
        45_000 -> send_resp(conn, 504, "")
      end
    end
  end

  setup %{tmp_dir: dir} do
    credential = "image-contract-#{System.unique_integer([:positive])}"
    upstream = server(:fixture, {Upstream, self()})
    {:ok, _} = Settings.Credentials.store(credential, "offline-image-key", "llm")
    {:ok, provider} = Provider.create(%{name: credential, credential: credential})

    {:ok, _api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: upstream <> "/v1"
      })

    {:ok, service} =
      Service.create(%{
        kind: :images,
        provider_id: provider.id,
        models: [@model],
        default_model: @model
      })

    settings = %{
      "services.image.enabled" => true,
      "image.accept_submissions" => true,
      "image.storage_dir" => dir,
      "image.default_generate_service" => service.id,
      "image.default_edit_service" => service.id,
      "image.upload_max_bytes" => 10_485_760,
      "image.resource_max_bytes" => 2_097_152
    }

    previous = for key <- Map.keys(settings), do: {key, :ets.lookup(:backplane_settings, key)}
    previous_tools = ToolRegistry.list_all() |> Enum.filter(&(&1.origin == {:managed, "image"}))

    on_exit(fn ->
      for {key, rows} <- previous do
        :ets.delete(:backplane_settings, key)
        :ets.insert(:backplane_settings, rows)
      end

      ToolRegistry.deregister_managed("image")
      ToolRegistry.register_managed("image", previous_tools)
    end)

    for {key, value} <- settings, do: assert(:ok = Settings.set(key, value))
    :ok = ToolRegistry.register_managed("image", Image.tools())
    {:ok, client, token} = Clients.issue_client(%{name: credential, scopes: ["image::*"]})

    {:ok, _} =
      Endpoints.create(%{
        name: "studio",
        mcp_enabled: true,
        mcp_prefixes: ["image"],
        models: [@model]
      })

    {:ok, _} = Endpoints.create(%{name: "dates", mcp_enabled: true, mcp_prefixes: ["day"]})
    %{base: server(:public, {Backplane.Api.Endpoint, []}), token: token, client: client}
  end

  for {era, path} <- [{"2025-11-25", "/mcp"}, {@modern, "/endpoints/studio/mcp"}] do
    @era era
    @path path
    test "discovery, upload, generate, read, edit and recovery through #{era}", ctx do
      ctx = Map.merge(ctx, %{era: @era, path: @path})
      assert ~w(image::cancel image::edit image::generate image::get_result) == tool_names(ctx)
      assert tool_names(%{ctx | path: "/endpoints/dates/mcp"}) == []

      generate =
        Enum.find(
          rpc(ctx, "tools/list", %{})["result"]["tools"],
          &(&1["name"] == "image::generate")
        )

      assert {:ok, receipt_schema} =
               Formata.JSONSchema.compile(generate["outputSchema"], format_assertion: true)

      templates = rpc(ctx, "resources/templates/list", %{})["result"]["resourceTemplates"]

      assert Enum.map(templates, & &1["uriTemplate"]) ==
               ~w(backplane-image://assets/{asset_id}/original backplane-image://assets/{asset_id}/preview)

      assert rpc(ctx, "resources/list", %{})["result"]["resources"] == []
      bad = call(ctx, "generate", %{"idempotency_key" => "missing-prompt"})
      assert bad["isError"] and bad["structuredContent"]["schema_version"] == 1

      assert is_nil(bad["structuredContent"]["operation_id"]) and
               bad["structuredContent"]["assets"] == []

      assert bad["structuredContent"]["error"]["code"] == "invalid_arguments"
      assert :ok == Formata.JSONSchema.validate(receipt_schema, bad["structuredContent"])
      assert upload(ctx, "not an image", "image/png").status == 400
      assert upload(ctx, @red, "image/jpeg").status == 400
      assert %{status: 201, body: uploaded} = upload(ctx, @red, "image/png")
      assert uploaded["width"] == 8 and uploaded["height"] == 6
      assert get_asset(ctx, uploaded).body == @red

      args = %{"idempotency_key" => "generate-one", "prompt" => "Paint a blue tile"}
      pending = for _ <- 1..2, do: Task.async(fn -> call(ctx, "generate", args) end)
      [first, replay] = Enum.map(pending, &Task.await(&1, 10_000))
      op = first["structuredContent"]["operation_id"]
      assert is_binary(op)
      assert first["structuredContent"]["status"] == "queued"
      assert :ok == Formata.JSONSchema.validate(receipt_schema, first["structuredContent"])
      assert first["content"] |> hd() |> Map.fetch!("text") =~ op
      assert replay["structuredContent"]["operation_id"] == op

      lookup = %{"idempotency_key" => "generate-one"}
      assert call(ctx, "get_result", lookup)["structuredContent"]["status"] == "queued"
      conflict = call(ctx, "generate", %{args | "prompt" => "another"})

      assert conflict["isError"] and
               conflict["structuredContent"]["error"]["code"] == "idempotency_conflict"

      start_supervised!({Worker, [name: nil]})

      assert_receive {:upstream, pid, "/v1/images/generations", ["Bearer offline-image-key"],
                      request},
                     10_000

      assert request["model"] == @model and request["prompt"] == args["prompt"]
      send(pid, {:finish, @blue})
      complete = poll(ctx, lookup)
      assert complete["structuredContent"]["operation_id"] == op
      assert :ok == Formata.JSONSchema.validate(receipt_schema, complete["structuredContent"])
      [asset] = complete["structuredContent"]["assets"]
      assert_media(complete, asset)
      no_preview = call(ctx, "get_result", Map.put(lookup, "include_preview", false))
      assert Enum.map(no_preview["content"], & &1["type"]) == ["text", "resource_link"]
      assert get_blob(ctx, asset["preview"]) |> digest() == asset["preview"]["sha256"]
      assert get_asset(ctx, asset).body == @blue
      assert get_blob(ctx, asset) == @blue
      assert asset["sha256"] == digest(@blue)
      assert get_asset(%{ctx | path: other_path(@path)}, asset).status == 404
      refute_receive {:upstream, _, _, _, _}, 50

      edit = %{
        "idempotency_key" => "edit-one",
        "prompt" => "Make the tile red",
        "target_asset_id" => asset["asset_id"],
        "reference_images" => [%{"asset_id" => uploaded["asset_id"], "role" => "style"}]
      }

      edited = call(ctx, "edit", edit)
      id = edited["structuredContent"]["operation_id"]
      assert is_binary(id)
      assert_receive {:upstream, pid, "/v1/images/edits", _, request}, 10_000

      assert Enum.map(request["images"], & &1["image_url"]) ==
               Enum.map([@blue, @red], &("data:image/png;base64," <> Base.encode64(&1)))

      send(pid, {:finish, @red})
      [new] = poll(ctx, %{"operation_id" => id})["structuredContent"]["assets"]
      assert new["asset_id"] != asset["asset_id"]
      assert get_blob(ctx, new) == @red
      assert get_asset(ctx, asset).body == @blue

      :ok = stop_supervised(Worker)
      :ok = stop_supervised(:public)
      ctx = %{ctx | base: server(:public, {Backplane.Api.Endpoint, []})}
      start_supervised!({Worker, [name: nil]})
      assert call(ctx, "cancel", %{"operation_id" => id})["structuredContent"]["assets"] == [new]
      assert poll(ctx, lookup)["structuredContent"]["assets"] == [asset]
      assert get_blob(ctx, asset) == @blue
      assert :ok == Settings.set("image.accept_submissions", false)
      assert tool_names(ctx) == ~w(image::cancel image::get_result)
      assert get_blob(ctx, new) == @red
      assert :ok == Settings.set("image.resource_max_bytes", 4)

      assert rpc(ctx, "resources/read", %{"uri" => asset["uri"]})["error"] |> inspect() =~
               "payload_too_large"

      assert get_asset(ctx, asset).body == @blue
      assert :ok == Settings.set("services.image.enabled", false)
      assert get_asset(ctx, asset).status == 403
      assert rpc(ctx, "resources/read", %{"uri" => asset["uri"]})["error"]
      refute_receive {:upstream, _, _, _, _}, 50
    end
  end

  test "image prompts, credentials, and media stay out of actual HTTP logs in both eras", ctx do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
    start_supervised!({Worker, [name: nil]})
    prompt = "private-image-telemetry-#{System.unique_integer([:positive])}"
    encoded = Base.encode64(@blue)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        for version <- ["2025-11-25", @modern] do
          endpoint = Map.merge(ctx, %{era: version, path: "/mcp"})
          key = "observe-" <> version
          call(endpoint, "generate", %{"idempotency_key" => key, "prompt" => prompt})
          assert_receive {:upstream, pid, "/v1/images/generations", _, _}, 10_000
          send(pid, {:finish, @blue})
          [asset] = poll(endpoint, %{"idempotency_key" => key})["structuredContent"]["assets"]
          assert get_blob(endpoint, asset) == @blue
        end
      end)

    assert log =~ "image::generate"

    for sensitive <- [prompt, ctx.token, "offline-image-key", encoded],
        do: refute(log =~ sensitive, "private image input appeared in the access log")
  end

  test "image discovery uses the current subject, access switch and admission policy", ctx do
    ctx = Map.merge(ctx, %{era: "2025-11-25", path: "/mcp"})

    auth = %{
      kind: :client_token,
      resource: :mcp,
      client_id: ctx.client.id,
      subject: nil,
      scopes: ["image::*"]
    }

    search = fn auth ->
      {:ok, result} =
        Backplane.Hub.Discover.search("image::", auth: auth, scope: ["tools"], limit: 10)

      Enum.map(result.tools, & &1.name)
    end

    completion = fn conn ->
      params = %{
        "ref" => %{"type" => "ref/tool", "name" => "lookup"},
        "argument" => %{"name" => "tool_name", "value" => "image::"}
      }

      rpc(conn, "completion/complete", params)["result"]["completion"]["values"]
    end

    assert "image::generate" in search.(auth)
    assert Enum.sort(completion.(ctx)) == tool_names(ctx)
    assert search.(%{}) == []

    {:ok, _, read_only} =
      Clients.issue_client(%{name: "image-result-only", scopes: ["image::get_result"]})

    restricted = %{ctx | token: read_only}
    assert completion.(restricted) == ["image::get_result"]
    assert Settings.set("image.accept_submissions", false) == :ok
    assert Enum.sort(search.(auth)) == ~w(image::cancel image::get_result)
    assert Enum.sort(completion.(ctx)) == ~w(image::cancel image::get_result)
    locks = for slot <- 1..2, do: {{Backplane.LLM.Images.Store, :upload, slot}, self()}

    try do
      for lock <- locks, do: assert(:global.set_lock(lock, [node()], 0))

      assert %{status: 429, body: %{"error" => %{"code" => "queue_full"}}} =
               upload(ctx, @blue, "image/png")
    after
      for lock <- locks, do: :global.del_lock(lock, [node()])
    end

    assert Settings.set("image.upload_max_bytes", 8) == :ok
    assert upload(ctx, @blue, "image/png").status == 413
    assert Settings.set("services.image.enabled", false) == :ok
    assert search.(auth) == []
    assert completion.(ctx) == []
    # Invalid body would be a media error if upload parsing ran.
    assert upload(ctx, "x", "text/plain").status == 403
    # Headers alone must suffice for denial. No upload bytes are sent on this socket.
    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, URI.parse(ctx.base).port, [:binary, active: false], 2_000)

    try do
      :ok =
        :gen_tcp.send(socket, [
          "POST /mcp/images/assets HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer ",
          ctx.token,
          "\r\nContent-Type: image/png\r\nContent-Length: 4096\r\n\r\n"
        ])

      assert {:ok, "HTTP/1.1 403" <> _} = :gen_tcp.recv(socket, 0, 2_000)
    after
      :gen_tcp.close(socket)
    end
  end

  test "cancel before submission, current read scopes, token rotation and expiry", ctx do
    ctx = Map.merge(ctx, %{era: "2025-11-25", path: "/mcp"})
    queued = call(ctx, "generate", %{"prompt" => "Cancelled", "idempotency_key" => "cancel"})
    query = %{"operation_id" => queued["structuredContent"]["operation_id"]}
    assert call(ctx, "cancel", query)["structuredContent"]["status"] == "cancelled"
    start_supervised!({Worker, [name: nil]})
    assert call(ctx, "get_result", query)["structuredContent"]["status"] == "cancelled"
    refute_receive {:upstream, _, _, _, _}, 750

    assert %{body: asset, status: 201} = upload(ctx, @red, "image/png")

    {:ok, _, other_token} =
      Clients.issue_client(%{name: "other-image-owner", scopes: ["image::*"]})

    assert get_asset(%{ctx | token: other_token}, asset).status == 404
    {:ok, _, rotated} = Clients.rotate_client_token(ctx.client)
    ctx = %{ctx | token: rotated}
    assert get_blob(ctx, asset) == @red
    {:ok, _} = Clients.update_client(ctx.client, %{scopes: ["image::generate"]})
    assert get_asset(ctx, asset).status == 403
    assert rpc(ctx, "resources/read", %{"uri" => asset["uri"]})["error"]

    assert rpc(ctx, "tasks/result", %{"id" => query["operation_id"]})["error"]["message"] ==
             "Task not found"

    {:ok, _} = Clients.update_client(ctx.client, %{scopes: ["image::*"]})

    Repo.update_all(from(a in Asset, where: a.id == ^asset["asset_id"]),
      set: [expires_at: DateTime.add(DateTime.utc_now(), -1)]
    )

    assert get_asset(ctx, asset).status == 410

    assert rpc(ctx, "resources/read", %{"uri" => asset["uri"]})["error"]["message"] =~
             "asset_expired"
  end

  test "OAuth grants bind assets and operations to the client, subject and MCP audience", ctx do
    alias Backplane.Auth
    suffix = Integer.to_string(System.unique_integer([:positive]))

    scopes =
      ~w(image::generate image::read_asset image::upload_asset image::get_result image::cancel)

    resources = [:mcp]

    clients =
      for n <- 1..2 do
        {:ok, %{client: client}} =
          Auth.OAuth.create_client(%{
            name: "Image OAuth #{suffix}-#{n}",
            scopes: scopes,
            resources: resources,
            redirect_uris: ["https://client.example.test/images"],
            confidential: true,
            pkce: true
          })

        client
      end

    [client, other_client] = clients

    [alice, bob] =
      for name <- ["alice", "bob"] do
        {:ok, user} =
          Auth.Accounts.create_user(%{email: "#{name}-#{suffix}@example.test", name: name})

        user
      end

    ctx = Map.merge(ctx, %{era: @modern, path: "/mcp", token: grant(alice, client, :mcp, scopes)})
    %{body: asset, status: 201} = upload(ctx, @blue, "image/png")
    assert get_blob(ctx, asset) == @blue
    queued = call(ctx, "generate", %{"prompt" => "Keep private", "idempotency_key" => "private"})
    op = queued["structuredContent"]["operation_id"]
    assert is_binary(op)

    for token <- [grant(bob, client, :mcp, scopes), grant(alice, other_client, :mcp, scopes)] do
      other = %{ctx | token: token}
      assert get_asset(other, asset).status == 404

      for action <- ["get_result", "cancel"] do
        assert call(other, action, %{"operation_id" => op})["structuredContent"]["error"]["code"] ==
                 "operation_not_found"
      end
    end

    named = %{ctx | path: "/endpoints/studio/mcp"}
    assert get_asset(named, asset).status == 401
    named_token = grant(alice, client, {:endpoint, "studio", :mcp}, scopes)
    assert get_asset(%{named | token: named_token}, asset).status == 404
    assert get_asset(%{ctx | token: named_token}, asset).status == 401

    # A still-valid MCP scope on another credential cannot rescue a revoked queued grant.
    {:ok, row} = Auth.Tokens.find_active_access_token(ctx.token)
    assert {:ok, _} = Auth.Tokens.revoke_token_by_id(row.id)
    start_supervised!({Worker, [name: nil]})
    ctx = %{ctx | token: grant(alice, client, :mcp, scopes)}
    assert get_blob(ctx, asset) == @blue
    query = %{"operation_id" => op}
    assert eventually_failed?(ctx, query, 30)
    refute_receive {:upstream, _, _, _, _}, 100
  end

  test "public receipt and status calls remain responsive beyond the MCP deadline", ctx do
    ctx = Map.merge(ctx, %{era: @modern, path: "/mcp"})
    start_supervised!({Worker, [name: nil]})

    {elapsed, reply} =
      :timer.tc(fn ->
        call(ctx, "generate", %{"prompt" => "Slow fixture", "idempotency_key" => "slow"})
      end)

    assert elapsed < 5_000_000
    id = reply["structuredContent"]["operation_id"]
    assert_receive {:upstream, pid, "/v1/images/generations", _, _}, 10_000
    query = %{"operation_id" => id}
    assert call(ctx, "get_result", query)["structuredContent"]["status"] == "running"
    Process.sleep(30_100)
    send(pid, {:finish, @blue})
    [asset] = poll(ctx, query)["structuredContent"]["assets"]
    assert get_blob(ctx, asset) == @blue
    refute_receive {:upstream, _, _, _, _}, 50
  end

  defp eventually_failed?(ctx, args, attempts) do
    case call(ctx, "get_result", args)["structuredContent"]["status"] do
      "failed" ->
        true

      _ when attempts > 0 ->
        Process.sleep(100)
        eventually_failed?(ctx, args, attempts - 1)

      _ ->
        false
    end
  end

  defp grant(user, client, resource, scopes) do
    alias Backplane.Auth
    alias Backplane.Oauth.Ecto.{AccessTokens, OauthMapper, Token}
    scope = Enum.join(scopes, " ")

    code =
      Repo.insert!(%Token{
        type: "code",
        value: Ecto.UUID.generate(),
        expires_at: System.system_time(:second) + 60,
        client_id: client.id,
        sub: user.id,
        scope: scope
      })

    {:ok, _} = Auth.TokenResources.bind_issued("code", client.id, code.value, resource)
    principal = client.id |> Auth.OAuth.get_client() |> OauthMapper.to_oauth_schema()

    {:ok, token} =
      AccessTokens.create(
        %{client: principal, sub: user.id, previous_code: code.value, scope: scope},
        refresh_token: true
      )

    {:ok, _} = Auth.TokenResources.bind_issued("access_token", client.id, token.value, resource)

    Repo.transact(fn ->
      grant = Auth.Grants.allow!(user, client, resource, scope)
      token_id = Repo.get_by!(Token, value: token.value).id
      Auth.Grants.snapshot(token_id, grant, user)
    end)
    |> then(fn result -> assert {:ok, _} = result end)

    token.value
  end

  test "decoder and volume failures prevent the first provider request; repaired installation works",
       ctx do
    ctx = Map.merge(ctx, %{era: @modern, path: "/mcp"})
    previous = System.get_env("BACKPLANE_IMAGE_PYTHON")

    restore = fn ->
      if previous,
        do: System.put_env("BACKPLANE_IMAGE_PYTHON", previous),
        else: System.delete_env("BACKPLANE_IMAGE_PYTHON")
    end

    on_exit(restore)
    start_supervised!({Worker, [name: nil]})

    for {cause, code} <- [{"codec", "image_service_unconfigured"}, {"volume", "storage_failure"}] do
      case cause do
        "codec" ->
          System.put_env("BACKPLANE_IMAGE_PYTHON", Path.join(ctx.tmp_dir, "absent"))

        "volume" ->
          restore.()
          file = Path.join(ctx.tmp_dir, "regular-file")
          File.write!(file, "not a directory")
          assert :ok == Settings.set("image.storage_dir", file)
      end

      result = call(ctx, "generate", %{"idempotency_key" => cause, "prompt" => "Paint a tile"})
      query = %{"operation_id" => result["structuredContent"]["operation_id"]}
      assert eventually_failed?(ctx, query, 60)

      assert %{"error" => %{"code" => ^code}, "submission_state" => "not_attempted"} =
               call(ctx, "get_result", query)["structuredContent"]

      refute_receive {:upstream, _, _, _, _}, 50
    end

    assert :ok == Settings.set("image.storage_dir", ctx.tmp_dir)
    result = call(ctx, "generate", %{"idempotency_key" => "repaired", "prompt" => "Paint a tile"})
    assert_receive {:upstream, pid, "/v1/images/generations", _, _}, 10_000
    send(pid, {:finish, @blue})

    [asset] =
      poll(ctx, %{"operation_id" => result["structuredContent"]["operation_id"]})[
        "structuredContent"
      ]["assets"]

    assert get_asset(ctx, asset).body == @blue
    refute_receive {:upstream, _, _, _, _}, 50
  end

  defp other_path("/mcp"), do: "/endpoints/studio/mcp"
  defp other_path(_), do: "/mcp"
  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp assert_media(result, asset) do
    assert [
             %{"type" => "text", "text" => text},
             %{"type" => "resource_link", "uri" => uri},
             %{"type" => "image", "data" => data, "mimeType" => mime}
           ] = result["content"]

    assert text =~ asset["asset_id"] and text =~ uri
    assert uri == asset["uri"] and mime == asset["preview"]["mime_type"]
    assert digest(Base.decode64!(data)) == asset["preview"]["sha256"]
  end

  defp server(id, plug) do
    opts = [plug: plug, port: 0]

    opts =
      if id == :fixture,
        do: Keyword.put(opts, :http_limits, %{request_timeout: 60_000}),
        else: opts

    pid = start_supervised!(Supervisor.child_spec({Gaoxy.HTTP, opts}, id: id))
    {:ok, {_, port}} = Gaoxy.info(pid, :http).local
    "http://127.0.0.1:#{port}"
  end

  defp poll(ctx, args, attempts \\ 120) do
    result = call(ctx, "get_result", args)

    if result["structuredContent"]["status"] in ["queued", "running", "submitting"] and
         attempts > 0 do
      Process.sleep(100)
      poll(ctx, args, attempts - 1)
    else
      assert result["structuredContent"]["status"] == "succeeded",
             inspect(result["structuredContent"])

      result
    end
  end

  defp tool_names(ctx) do
    rpc(ctx, "tools/list", %{})["result"]["tools"]
    |> Enum.map(& &1["name"])
    |> Enum.filter(&String.starts_with?(&1, "image::"))
    |> Enum.sort()
  end

  defp call(ctx, action, args),
    do: rpc(ctx, "tools/call", %{"name" => "image::" <> action, "arguments" => args})["result"]

  defp rpc(ctx, method, params) do
    headers = [
      {"authorization", "Bearer " <> ctx.token},
      {"accept", "application/json"},
      {"idempotency-key", "transport-retry"}
    ]

    {params, headers} =
      if ctx.era == @modern do
        meta = %{
          "io.modelcontextprotocol/protocolVersion" => @modern,
          "io.modelcontextprotocol/clientCapabilities" => %{},
          "io.modelcontextprotocol/clientInfo" => %{"name" => "image-test", "version" => "1"}
        }

        name = params["name"] || params["uri"]
        headers = [{"mcp-method", method}, {"mcp-protocol-version", @modern} | headers]

        {Map.put(params, "_meta", meta),
         if(name, do: [{"mcp-name", name} | headers], else: headers)}
      else
        {params, headers}
      end

    response =
      HTTPClient.post!(ctx.base <> ctx.path,
        headers: headers,
        json: %{jsonrpc: "2.0", id: 1, method: method, params: params},
        retry: false
      )

    assert response.status == 200, inspect(response.body)

    if method in ["tools/call", "resources/read"],
      do: assert(response.headers["cache-control"] == ["private, no-store"])

    response.body
  end

  defp upload(ctx, bytes, mime),
    do:
      HTTPClient.post!(ctx.base <> ctx.path <> "/images/assets",
        headers: [{"authorization", "Bearer " <> ctx.token}, {"content-type", mime}],
        body: bytes,
        retry: false
      )

  defp get_asset(ctx, asset),
    do:
      HTTPClient.get!(ctx.base <> ctx.path <> "/images/assets/" <> asset["asset_id"],
        headers: [{"authorization", "Bearer " <> ctx.token}],
        decode_body: false,
        retry: false
      )

  defp get_blob(ctx, asset) do
    assert [%{"blob" => data, "mimeType" => mime, "uri" => uri}] =
             rpc(ctx, "resources/read", %{"uri" => asset["uri"]})["result"]["contents"]

    assert uri == asset["uri"] and mime == asset["mime_type"]
    Base.decode64!(data)
  end
end
