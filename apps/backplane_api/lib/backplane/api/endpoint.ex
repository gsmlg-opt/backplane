defmodule Backplane.Api.Endpoint do
  use Phoenix.Endpoint, otp_app: :backplane_api

  @session_options [
    store: :cookie,
    key: "_backplane_api_key",
    signing_salt: "bkpln_api_salt",
    secure: Application.compile_env(:backplane, :env, :prod) == :prod,
    http_only: true,
    same_site: "Lax"
  ]

  # Allows the 512 KiB logical capture payload plus Phoenix's channel envelope,
  # while bounding hostile frames before JSON decoding and channel dispatch.
  @host_agent_max_frame_size Backplane.HostProtocol.Limits.max_message_bytes()

  socket("/host-agent/socket", Backplane.Api.HostAgentSocket,
    websocket: [
      serializer: [
        {Phoenix.Socket.V2.JSONSerializer, "~> 2.0.0"},
        {Backplane.Api.HostETFSerializer, "~> 3.0.0"}
      ],
      compress: false,
      connect_info: [:x_headers, :peer_data],
      max_frame_size: @host_agent_max_frame_size
    ],
    longpoll: false
  )

  if code_reloading? do
    socket("/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket)
    plug(Phoenix.LiveReloader)
    plug(Phoenix.CodeReloader)

    plug(DuskmoonBundler.DevServer,
      profile: :backplane_api,
      root: Path.expand("../../../assets/js", __DIR__),
      prefix: "/assets/js"
    )
  end

  plug(Plug.Static,
    at: "/",
    from: :backplane_api,
    gzip: false,
    only: Backplane.Api.static_paths()
  )

  plug(Backplane.LLM.Google.RequestAuthPlug)
  plug(Backplane.LLM.Antigravity.RequestAuthPlug)
  plug(Plug.RequestId)
  plug(Backplane.Observability.ContextPlug)

  plug(Plug.Telemetry,
    event_prefix: [:phoenix, :endpoint],
    log: {__MODULE__, :request_log_level, []}
  )

  plug(Backplane.Api.ImageAssetsPlug)
  plug(Backplane.Api.EndpointsPlug)
  plug(Backplane.Api.TitlePlug)
  plug(Backplane.LLM.ProxyPlug)

  plug(Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library(),
    body_reader: {Backplane.Api.Auth.RawBodyReader, :read_body, []}
  )

  plug(Plug.MethodOverride)
  # Short-circuit HEAD on the MCP endpoint before Plug.Head rewrites it to GET.
  # Otherwise a HEAD hits the SSE stream handler and never completes, pinning the
  # upstream connection a reverse proxy may reuse for the next request.
  plug(:mcp_head_no_content)
  plug(Plug.Head)
  plug(Plug.Session, @session_options)
  plug(Backplane.Api.Router)

  @doc false
  def request_log_level(%{path_info: ["login", "resume" | _]}), do: false
  def request_log_level(%{path_info: ["invitations" | _]}), do: false
  def request_log_level(%{path_info: ["email", "verify" | _]}), do: false
  def request_log_level(%{path_info: ["password", "reset" | _]}), do: false
  def request_log_level(_conn), do: :info

  defp mcp_head_no_content(%Plug.Conn{method: "HEAD", path_info: ["mcp" | _]} = conn, _opts) do
    conn |> send_resp(204, "") |> halt()
  end

  defp mcp_head_no_content(conn, _opts), do: conn
end
