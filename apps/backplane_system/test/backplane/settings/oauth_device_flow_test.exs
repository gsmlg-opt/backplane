defmodule Backplane.Settings.OAuthDeviceFlowTest do
  use ExUnit.Case, async: false

  alias Backplane.Settings.OAuthDeviceFlow

  defmodule DeviceEndpoint do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      body =
        case conn.request_path do
          "/device" ->
            %{device_code: "device", user_code: "user", verification_uri: "https://example.test"}

          "/token" ->
            %{access_token: "granted"}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Formata.JSON.encode!(body))
    end
  end

  test "device request and polling use the explicit outbound proxy" do
    pid = start_supervised!({Gaoxy.HTTP, plug: {DeviceEndpoint, []}, port: 0})
    %{local: {:ok, {_ip, port}}} = Gaoxy.info(pid, :http)
    previous = Application.get_env(:backplane, OAuthDeviceFlow, [])

    Application.put_env(:backplane, OAuthDeviceFlow,
      google_device_url: "http://127.0.0.1:1/device",
      google_token_url: "http://127.0.0.1:1/token"
    )

    on_exit(fn ->
      Application.put_env(:backplane, OAuthDeviceFlow, previous)
    end)

    opts = [client_id: "test", proxy: {:http, "127.0.0.1", port, []}]
    assert {:ok, %{device_code: code}} = OAuthDeviceFlow.request_device_code(:google_oauth, opts)
    assert {:ok, %{access_token: "granted"}} = OAuthDeviceFlow.poll(:google_oauth, code, opts)
  end
end
