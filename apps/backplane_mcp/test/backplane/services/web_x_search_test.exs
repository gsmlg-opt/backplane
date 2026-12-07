defmodule Backplane.Services.WebXSearchTest do
  use BackplaneMcp.DataCase, async: false

  alias Backplane.OutboundProxies
  alias Backplane.Services.Web
  alias Backplane.Settings
  alias Backplane.Settings.Credentials
  alias Backplane.Settings.OAuthRefresher

  setup do
    previous = Application.get_env(:backplane, :web_x_search_http_options)

    Application.put_env(:backplane, :web_x_search_http_options,
      adapter: {HTTP.Test, Backplane.Services.WebXSearch}
    )

    Settings.set("services.web.enabled", true)
    Settings.set("services.web_x_search.credential", nil)
    Settings.set("services.web_x_search.model", nil)

    on_exit(fn ->
      if previous do
        Application.put_env(:backplane, :web_x_search_http_options, previous)
      else
        Application.delete_env(:backplane, :web_x_search_http_options)
      end
    end)

    :ok
  end

  test "web service exposes web::x_search with ManagedService-shaped fields" do
    tool = x_search_tool()

    assert tool.name == "web::x_search"
    assert is_binary(tool.description)
    assert is_map(tool.input_schema)
    assert is_function(tool.handler, 1)
    assert Map.keys(tool.input_schema["properties"]) == ["query"]
    assert get_in(tool.input_schema, ["properties", "query", "type"]) == "string"
    assert get_in(tool.input_schema, ["properties", "query", "description"]) == "Search text"
    assert tool.input_schema["required"] == ["query"]
    assert tool.input_schema["additionalProperties"] == false
  end

  test "web::x_search calls xAI Responses API with configured API key credential" do
    {:ok, _} = Credentials.store("xai-api-key", "xai-secret", "service")
    Settings.set("services.web_x_search.credential", "xai-api-key")

    HTTP.Test.stub(Backplane.Services.WebXSearch, fn request ->
      body = IO.iodata_to_binary(request.body)

      assert request.url.path == "/v1/responses"
      assert request.transport_options[:proxy] == nil
      assert HTTP.Headers.get(request.headers, "authorization") == "Bearer xai-secret"

      decoded = Formata.JSON.decode!(body)
      assert decoded["model"] == "grok-4.3"

      assert decoded["input"] == [
               %{"role" => "user", "content" => "what are people saying about elixir?"}
             ]

      assert decoded["tools"] == [%{"type" => "x_search"}]

      HTTP.Test.json(%{
        "id" => "resp_1",
        "model" => "grok-4.3",
        "output" => [
          %{
            "type" => "message",
            "role" => "assistant",
            "content" => [
              %{
                "type" => "output_text",
                "text" => "Elixir discussion is active.",
                "annotations" => [
                  %{
                    "type" => "url_citation",
                    "url" => "https://x.com/elixirlang/status/1",
                    "title" => "Elixir"
                  }
                ]
              }
            ]
          }
        ],
        "citations" => ["https://x.com/elixirlang/status/2"],
        "usage" => %{"num_server_side_tools_used" => 1}
      })
    end)

    assert {:ok, result} =
             x_search_tool().handler.(%{
               "query" => "what are people saying about elixir?"
             })

    assert Map.keys(result) |> Enum.sort() == ["citations", "query", "result"]
    assert result["query"] == "what are people saying about elixir?"
    assert result["result"] == "Elixir discussion is active."
    assert "https://x.com/elixirlang/status/1" in result["citations"]
    assert "https://x.com/elixirlang/status/2" in result["citations"]
  end

  test "web::x_search uses configured xAI OAuth credential when no credential argument is provided" do
    future_ms = System.system_time(:millisecond) + 60 * 60 * 1000

    {:ok, _} =
      Credentials.store_device_token(
        "xai-grok",
        "xai_oauth",
        %{
          "type" => "xai_grok_oauth",
          "auth_mode" => "grok",
          "access_token" => "xai-oauth-access",
          "refresh_token" => "xai-refresh",
          "expires_at" => future_ms
        },
        %{"auth_mode" => "grok"}
      )

    Settings.set("services.web_x_search.credential", "xai-grok")

    HTTP.Test.stub(Backplane.Services.WebXSearch, fn request ->
      body = IO.iodata_to_binary(request.body)

      assert request.url.path == "/v1/responses"
      assert HTTP.Headers.get(request.headers, "authorization") == "Bearer xai-oauth-access"

      decoded = Formata.JSON.decode!(body)
      assert decoded["tools"] == [%{"type" => "x_search"}]

      HTTP.Test.json(%{
        "id" => "resp_oauth",
        "model" => "grok-4.3",
        "output" => [
          %{
            "type" => "message",
            "content" => [%{"type" => "output_text", "text" => "OAuth-backed X result."}]
          }
        ],
        "usage" => %{}
      })
    end)

    assert {:ok, result} =
             x_search_tool().handler.(%{
               "query" => "latest from xai"
             })

    assert result["result"] == "OAuth-backed X result."
  end

  test "an expired OAuth credential and the X Search request use their independent proxies" do
    {:ok, auth_proxy} =
      OutboundProxies.save(%OutboundProxies{}, %{name: "auth", url: "http://auth-proxy.test:3128"})

    {:ok, api_proxy} =
      OutboundProxies.save(%OutboundProxies{}, %{name: "data", url: "http://data-proxy.test:3128"})

    :ok =
      OutboundProxies.set_bindings(%{"services.web_x_search.outbound_proxy_id" => api_proxy.id})

    previous = Application.get_env(:backplane, OAuthRefresher)

    Application.put_env(:backplane, OAuthRefresher,
      http_options: [adapter: {HTTP.Test, OAuthRefresher}]
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:backplane, OAuthRefresher, previous),
        else: Application.delete_env(:backplane, OAuthRefresher)
    end)

    credential = "xai-refresh-with-proxy"

    {:ok, _credential} =
      Credentials.store_device_token(
        credential,
        "xai_oauth",
        %{
          "access_token" => "expired",
          "refresh_token" => "refresh-token",
          "expires_at" => System.system_time(:millisecond) - 1000
        },
        %{},
        outbound_proxy_id: auth_proxy.id
      )

    :ok = Settings.set("services.web_x_search.credential", credential)

    HTTP.Test.expect(OAuthRefresher, fn request ->
      assert request.transport_options[:proxy] == {:http, "auth-proxy.test", 3128, []}
      HTTP.Test.json(%{"access_token" => "refreshed", "expires_in" => 3600})
    end)

    HTTP.Test.expect(Backplane.Services.WebXSearch, fn request ->
      assert request.transport_options[:proxy] == {:http, "data-proxy.test", 3128, []}
      assert HTTP.Headers.get(request.headers, "authorization") == "Bearer refreshed"
      HTTP.Test.json(%{"output_text" => "Search result"})
    end)

    assert {:ok, _result} = x_search_tool().handler.(%{"query" => "elixir"})
  end

  defp x_search_tool do
    Enum.find(Web.tools(), &(&1.name == "web::x_search")) ||
      flunk("expected web::x_search to be registered")
  end
end
