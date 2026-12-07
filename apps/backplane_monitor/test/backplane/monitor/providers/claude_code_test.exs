defmodule Backplane.Monitor.Providers.ClaudeCodeTest do
  use ExUnit.Case, async: false

  alias Backplane.Monitor.Providers.ClaudeCode

  defmodule UsageEndpoint do
    use Plug.Router

    plug(:match)
    plug(:dispatch)

    get "/api/oauth/usage" do
      headers = Map.new(conn.req_headers)

      if headers["authorization"] == "Bearer sk-ant-oat01-usage" and
           headers["anthropic-beta"] == "oauth-2025-04-20" do
        body = %{
          "five_hour" => %{"utilization" => 2.0},
          "seven_day" => %{"utilization" => 1.0}
        }

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Formata.JSON.encode!(body))
      else
        send_resp(conn, 401, "missing auth headers")
      end
    end

    match _ do
      send_resp(conn, 404, "not found")
    end
  end

  test "fetch_oauth/2 contacts the usage endpoint directly when HTTP_PROXY is set" do
    {:ok, pid} = Gaoxy.HTTP.start_link(plug: {__MODULE__.UsageEndpoint, []}, port: 0)
    %{local: {:ok, {_ip, port}}} = Gaoxy.info(pid, :http)

    previous_opts = Application.get_env(:backplane, :claude_code_monitor_http_options)

    previous_env =
      snapshot_env(~w[HTTP_PROXY NO_PROXY no_proxy])

    Application.delete_env(:backplane, :claude_code_monitor_http_options)
    System.put_env("HTTP_PROXY", "http://127.0.0.1:1")
    System.delete_env("NO_PROXY")
    System.delete_env("no_proxy")

    on_exit(fn ->
      if previous_opts do
        Application.put_env(:backplane, :claude_code_monitor_http_options, previous_opts)
      else
        Application.delete_env(:backplane, :claude_code_monitor_http_options)
      end

      restore_env(previous_env)

      try do
        Gaoxy.stop(pid)
      catch
        :exit, _ -> :ok
      end
    end)

    assert {:ok, result} =
             ClaudeCode.fetch_oauth("sk-ant-oat01-usage", %{
               "api_url" => "http://127.0.0.1:#{port}/api/oauth/usage"
             })

    assert result.provider == "claude_code"
    assert result.usage["five_hour"]["utilization"] == 2.0
  end

  defp snapshot_env(names) do
    Map.new(names, fn name -> {name, System.get_env(name)} end)
  end

  defp restore_env(snapshot) do
    Enum.each(snapshot, fn
      {name, nil} -> System.delete_env(name)
      {name, value} -> System.put_env(name, value)
    end)
  end
end
