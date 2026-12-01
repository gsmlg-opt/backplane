defmodule Backplane.Admin.OutboundProxyIntegrationTest do
  use Backplane.Admin.LiveCase, async: false

  alias Backplane.LLM.{
    ModelResolver,
    Provider,
    ProviderApi,
    ProviderModel,
    ProviderModelSurface,
    Router
  }

  alias Backplane.OutboundProxies
  alias Backplane.Plugins
  alias Backplane.Proxy.{ProtocolClient, Upstreams}
  alias Backplane.Settings.Credentials
  alias Backplane.Skills.SkillSources

  test "LLM chat uses the selected HTTP proxy" do
    response = %{
      "id" => "chatcmpl-via-proxy",
      "object" => "chat.completion",
      "model" => "model",
      "choices" => [
        %{
          "index" => 0,
          "message" => %{"role" => "assistant", "content" => "ok"},
          "finish_reason" => "stop"
        }
      ]
    }

    {proxy, request} = start_proxy(200, Formata.JSON.encode!(response))
    {:ok, _} = Credentials.store("outbound-proxy-test", "placeholder", "llm")

    {:ok, provider} =
      Provider.create(%{
        name: "proxy-test",
        credential: "outbound-proxy-test",
        outbound_proxy_id: proxy.id
      })

    {:ok, api} =
      ProviderApi.create(%{
        provider_id: provider.id,
        api_surface: :openai,
        base_url: "http://llm.example.invalid/v1"
      })

    {:ok, model} = ProviderModel.create(%{provider_id: provider.id, model: "model"})

    {:ok, _} =
      ProviderModelSurface.create(%{provider_model_id: model.id, provider_api_id: api.id})

    ModelResolver.clear_cache()

    body =
      Formata.JSON.encode!(%{
        "model" => "proxy-test/model",
        "messages" => [%{"role" => "user", "content" => "hi"}]
      })

    conn =
      :post
      |> Plug.Test.conn("/v1/chat/completions", body)
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Router.call(Router.init([]))

    assert conn.status == 200
    assert conn.resp_body =~ "chatcmpl-via-proxy"

    assert Task.await(request) ==
             "POST http://llm.example.invalid/v1/chat/completions HTTP/1.1\r\n"
  end

  test "MCP HTTP uses the selected proxy from its persisted upstream configuration" do
    {proxy, request} = start_proxy(200, ~s({"jsonrpc":"2.0","id":1,"result":{"tools":[]}}))

    {:ok, upstream} =
      Upstreams.create(%{
        name: "proxy-test",
        prefix: "proxy-test",
        transport: "http",
        url: "http://mcp.example.invalid/mcp",
        outbound_proxy_id: proxy.id,
        enabled: false
      })

    {:streamable_http, options} =
      upstream
      |> Upstreams.runtime_config()
      |> ProtocolClient.client_options()
      |> Keyword.fetch!(:transport)

    request_body = ~s({"jsonrpc":"2.0","id":1,"method":"tools/list"})
    http_request = Backplane.McpProtocol.HTTP.post(options[:url], %{}, request_body)

    assert {:ok, %{status: 200}} =
             Backplane.McpProtocol.HTTP.request(http_request, options[:http_options])

    assert Task.await(request) == "POST http://mcp.example.invalid/mcp HTTP/1.1\r\n"

    {second_proxy, request} = start_proxy(200, "{}", "Second")
    {:ok, _} = Upstreams.update(upstream, %{outbound_proxy_id: second_proxy.id})

    assert {:ok, %{status: 200}} =
             Backplane.McpProtocol.HTTP.request(http_request, options[:http_options])

    assert Task.await(request) == "POST http://mcp.example.invalid/mcp HTTP/1.1\r\n"
  end

  test "Skills GitHub discovery uses the selected proxy and propagates a rejected tunnel" do
    {proxy, request} = start_proxy(502, "")

    {:ok, source} =
      SkillSources.create(%{
        name: "proxy-test",
        url: "example/skills",
        outbound_proxy_id: proxy.id
      })

    assert {:error, _} = SkillSources.list_remote_skills(source)
    assert Task.await(request) =~ "CONNECT api.github.com:443 HTTP/1.1"
  end

  test "Plugin Git sync uses the selected proxy and propagates a rejected tunnel" do
    {proxy, request} = start_proxy(502, "")

    {:ok, source} =
      Plugins.create_source(%{
        name: "proxy-test",
        url: "https://github.com/example/plugins",
        outbound_proxy_id: proxy.id
      })

    assert {:error, {:git_failed, _}} = Plugins.Sync.run(source.id)
    assert Task.await(request) =~ "CONNECT github.com:443 HTTP/1.1"
  end

  defp start_proxy(status, body, name \\ "Local") do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, packet: :line])

    {:ok, port} = :inet.port(listener)

    {:ok, proxy} =
      OutboundProxies.save(%OutboundProxies{}, %{name: name, url: "http://127.0.0.1:#{port}"})

    task =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        {:ok, request} = :gen_tcp.recv(socket, 0, 5_000)
        length = read_headers(socket, 0)
        :ok = :inet.setopts(socket, packet: :raw)
        if length > 0, do: {:ok, _} = :gen_tcp.recv(socket, length, 5_000)

        :ok =
          :gen_tcp.send(socket, [
            "HTTP/1.1 #{status} Test\r\n",
            "Content-Type: application/json\r\n",
            "Content-Length: #{byte_size(body)}\r\n",
            "Connection: close\r\n\r\n",
            body
          ])

        :ok = :gen_tcp.close(socket)
        request
      end)

    {proxy, task}
  end

  defp read_headers(socket, length) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, "\r\n"} ->
        length

      {:ok, header} ->
        case String.downcase(header) do
          "content-length:" <> value ->
            read_headers(socket, value |> String.trim() |> String.to_integer())

          _ ->
            read_headers(socket, length)
        end
    end
  end
end
