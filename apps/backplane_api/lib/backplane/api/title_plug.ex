defmodule Backplane.Api.TitlePlug do
  @moduledoc "Authenticated, bounded JSON ingress for the session title service."
  @behaviour Plug
  import Plug.Conn

  alias Backplane.Auth.ResourceAuthPlug
  alias Backplane.LLM.{ResourceAuthorization, Titles}
  alias Backplane.Observability.Context

  @auth ResourceAuthPlug.init(
          resource: :v1,
          required_scope: {ResourceAuthorization, :required_scope, []}
        )
  @body_limit 32 * 1024

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: "POST", path_info: ["api", "llm", "titles"]} = conn, _) do
    conn = conn |> request_id() |> ResourceAuthPlug.call(@auth)
    conn = if conn.halted, do: conn, else: ResourceAuthorization.call(conn, [])

    if conn.halted do
      Titles.reject(conn, %{
        status: conn.status,
        code: "authorization_failed",
        message: "Access denied"
      })

      conn
    else
      generate(conn)
    end
  end

  def call(conn, _), do: conn

  def not_found(conn) do
    conn |> request_id() |> reject(404, "not_found", "Endpoint not found")
  end

  defp generate(conn) do
    with :ok <- content_type(conn),
         :ok <- content_length(conn),
         {:ok, body, conn} <- read_body(conn, length: @body_limit, read_length: @body_limit),
         true <- byte_size(body) <= @body_limit,
         {:ok, params} <- Formata.JSON.decode(body) do
      case Titles.generate_with_conn(conn, params) do
        {_, %{halted: true} = conn} -> conn
        {{:ok, result}, conn} -> reply(conn, 200, result)
        {{:error, error}, conn} -> error_reply(conn, error)
      end
    else
      :unsupported -> reject(conn, 415, "unsupported_media_type", "Use application/json")
      {:more, _, conn} -> reject(conn, 413, "body_too_large", "JSON body exceeds 32 KiB")
      false -> reject(conn, 413, "body_too_large", "JSON body exceeds 32 KiB")
      _ -> reject(conn, 400, "invalid_json", "Invalid JSON body")
    end
  end

  defp content_type(conn) do
    with [value] <- get_req_header(conn, "content-type"),
         {:ok, "application", "json", _} <- Plug.Conn.Utils.media_type(value) do
      :ok
    else
      _ -> :unsupported
    end
  end

  defp content_length(conn) do
    case get_req_header(conn, "content-length") do
      [] ->
        :ok

      [value] ->
        case Integer.parse(value) do
          {n, ""} when n in 0..@body_limit -> :ok
          _ -> false
        end

      _ ->
        false
    end
  end

  defp reject(conn, status, code, message) do
    error = %{status: status, code: code, message: message}
    Titles.reject(conn, error)
    error_reply(conn, error)
  end

  defp error_reply(conn, error) do
    conn =
      case error[:retry_after] do
        n when is_integer(n) -> put_resp_header(conn, "retry-after", Integer.to_string(n))
        _ -> conn
      end

    [id] = get_resp_header(conn, "x-request-id")
    reply(conn, error.status, %{error: Map.take(error, [:code, :message]), request_id: id})
  end

  defp reply(conn, status, data) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Formata.JSON.encode!(data))
    |> halt()
  end

  # Plug.RequestId also accepts opaque IDs up to 200 bytes. This contract only
  # echoes printable ASCII up to 128, consistently across headers, logs and JSON.
  defp request_id(conn) do
    case get_resp_header(conn, "x-request-id") do
      [id] when byte_size(id) in 1..128 ->
        if Regex.match?(~r/\A[ -~]+\z/, id), do: conn, else: new_id(conn)

      _ ->
        new_id(conn)
    end
  end

  defp new_id(conn) do
    id = Plug.RequestId.generate()
    Logger.metadata(request_id: id)
    context = Context.get(conn) || Context.root()
    conn |> put_resp_header("x-request-id", id) |> Context.put(%{context | request_id: id})
  end
end
