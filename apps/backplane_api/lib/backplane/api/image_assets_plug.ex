defmodule Backplane.Api.ImageAssetsPlug do
  @moduledoc "Authenticated binary upload and download on root and named MCP resources."

  import Plug.Conn

  alias Backplane.Auth.{BearerChallenge, ResourceAuthPlug, Resources}
  alias Backplane.Clients
  alias Backplane.LLM.Images

  @behaviour Plug
  @auth ResourceAuthPlug.init(resource: :mcp, required_scope: {__MODULE__, :scope, []})
  @types ["image/png", "image/jpeg", "image/webp"]

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{path_info: ["mcp", "images", "assets" | rest]} = conn, _opts),
    do: serve(conn, rest)

  def call(conn, _opts), do: conn

  def scope(%{method: "POST"}), do: Resources.image_asset_scope(:upload)
  def scope(_conn), do: Resources.image_asset_scope(:read)

  def serve(conn, rest) do
    conn =
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> ResourceAuthPlug.call(@auth)

    cond do
      conn.halted -> conn
      not permitted?(conn) -> forbidden(conn)
      true -> dispatch(conn, conn.method, rest) |> halt()
    end
  end

  defp permitted?(%{assigns: %{resource_auth: %{kind: kind, scopes: scopes}}} = conn)
       when kind in [:client_token, :oauth],
       do:
         Backplane.Settings.get("services.image.enabled") == true and
           Clients.scope_matches?(scopes, scope(conn))

  defp permitted?(_), do: false

  defp forbidden(conn) do
    conn
    |> BearerChallenge.put(conn.assigns.resource_auth.resource,
      error: "insufficient_scope",
      scope: scope(conn)
    )
    |> error(:forbidden)
    |> halt()
  end

  defp dispatch(conn, "POST", []) do
    budget = Images.Store.upload_limit()

    with true <- budget > 0,
         [mime] when mime in @types <- get_req_header(conn, "content-type"),
         {:ok, bytes, conn} when byte_size(bytes) <= budget <-
           read_body(conn, length: budget, read_length: min(budget, 65_536)),
         {:ok, asset} <- Images.upload(bytes, mime, conn.assigns.resource_auth) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(201, Formata.JSON.encode!(asset))
    else
      false -> error(conn, :image_service_unconfigured)
      {:error, code} -> error(conn, code)
      {:more, _, conn} -> error(conn, :payload_too_large)
      {:ok, _, conn} -> error(conn, :payload_too_large)
      _ -> error(conn, :invalid_image)
    end
  end

  defp dispatch(conn, "GET", [id]) do
    conn = fetch_query_params(conn)

    with {:ok, ^id} <- Ecto.UUID.cast(id),
         variant when variant in ["preview", "original"] <-
           Map.get(conn.query_params, "variant", "original"),
         {:ok, asset, bytes} <-
           Images.read(
             id,
             if(variant == "preview", do: :preview, else: :original),
             conn.assigns.resource_auth
           ) do
      conn
      |> put_resp_header("content-type", asset["mime_type"])
      |> put_resp_header("x-content-type-options", "nosniff")
      |> send_resp(200, bytes)
    else
      {:error, code} -> error(conn, code)
      _ -> error(conn, :asset_not_found)
    end
  end

  defp dispatch(conn, _, _), do: error(conn, :asset_not_found)

  defp error(conn, code) do
    {status, safe_code} =
      case code do
        code when code in [:asset_not_found, :not_found] -> {404, :asset_not_found}
        :asset_expired -> {410, code}
        code when code in [:forbidden, :unauthorized] -> {403, code}
        :payload_too_large -> {413, code}
        :queue_full -> {429, code}
        code when code in [:invalid_image, :invalid_arguments] -> {400, code}
        code when code in [:image_service_disabled, :image_service_unconfigured] -> {503, code}
        _ -> {503, :storage_failure}
      end

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Formata.JSON.encode!(%{error: %{code: safe_code}}))
  end
end
