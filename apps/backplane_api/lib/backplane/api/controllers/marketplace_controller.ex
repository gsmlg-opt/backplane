defmodule Backplane.Api.MarketplaceController do
  @moduledoc "Read-only distribution of a marketplace's pinned releases."
  use Backplane.Api, :controller
  alias Backplane.Api.PluginController
  alias Backplane.Plugins.{MarketplaceGit, Marketplaces}

  def catalog(conn, %{"slug" => slug} = params) do
    if registry_client?(params["client"]) do
      with {:ok, releases} <- Marketplaces.catalog(slug) do
        json(conn, %{data: Enum.map(releases, &scoped(&1, slug)), next_cursor: nil})
      else
        error -> failure(conn, error)
      end
    else
      failure(conn, {:error, :not_found})
    end
  end

  def catalog(conn, _), do: failure(conn, {:error, :not_found})

  def resolve(conn, %{"slug" => slug} = params) do
    if registry_client?(params["client"]) do
      with id when is_binary(id) <- params["plugin_id"],
           release_id when is_nil(release_id) or is_binary(release_id) <- params["release_id"],
           {:ok, releases} <- Marketplaces.catalog(slug),
           release when not is_nil(release) <-
             Enum.find(
               releases,
               &(&1.plugin_id == id and (is_nil(release_id) or &1.release_id == release_id))
             ) do
        json(conn, scoped(release, slug))
      else
        _ -> failure(conn, {:error, :not_found})
      end
    else
      failure(conn, {:error, :not_found})
    end
  end

  def resolve(conn, _), do: failure(conn, {:error, :not_found})

  def artifact(conn, %{"slug" => slug, "digest" => digest} = params) do
    if registry_client?(params["client"]) do
      serve_artifact(conn, slug, digest)
    else
      failure(conn, {:error, :not_found})
    end
  end

  def artifact(conn, _), do: failure(conn, {:error, :not_found})

  defp serve_artifact(conn, slug, digest) do
    PluginController.artifact_response(
      conn,
      digest,
      Marketplaces.artifact_by_digest(slug, digest)
    )
  end

  def advertise(conn, %{"repository" => repo, "service" => "git-upload-pack"}),
    do: git(conn, repo, :advertise, "")

  def advertise(conn, _), do: failure(conn, {:error, :not_found})

  def upload(conn, %{"repository" => repo}) do
    if String.ends_with?(repo, ".git") do
      git(conn, repo, :upload, "")
    else
      case get_req_header(conn, "content-type") do
        ["application/x-git-upload-pack-request"] ->
          case read_body(conn, length: 1_048_576) do
            {:ok, body, conn} -> git(conn, repo, :upload, body)
            {:more, _, conn} -> failure(conn, {:error, :request_too_large})
            {:error, _} -> failure(conn, {:error, :invalid_git_request})
          end

        _ ->
          conn |> put_status(415) |> json(%{error: %{code: "invalid_content_type"}})
      end
    end
  end

  def legacy_git(%{method: "GET"} = conn, %{
        "slug" => slug,
        "client" => client,
        "service" => "git-upload-pack"
      })
      when client in ["codex.git", "cursor.git"] do
    redirect_git(conn, slug)
  end

  def legacy_git(%{method: "POST"} = conn, %{"slug" => slug, "client" => client})
      when client in ["codex.git", "cursor.git"] do
    redirect_git(conn, slug)
  end

  def legacy_git(conn, _), do: failure(conn, {:error, :not_found})

  defp git(conn, repo, action, body) do
    slug = String.replace_suffix(repo, ".git", "")

    cond do
      slug == "" or String.ends_with?(slug, ".git") ->
        failure(conn, {:error, :not_found})

      repo == slug ->
        serve_git(conn, slug, action, body)

      true ->
        case Marketplaces.catalog(slug) do
          {:ok, _} -> redirect_git(conn, slug)
          error -> failure(conn, error)
        end
    end
  end

  defp serve_git(conn, slug, action, body) do
    deliver = fn file ->
      case Backplane.Api.MarketplaceAuthorization.call(conn, []) do
        %{halted: true} = denied ->
          denied

        authorized ->
          # Gaoxy streams file chunks synchronously under transport backpressure.
          authorized |> git_headers(action) |> send_file(200, file)
      end
    end

    case MarketplaceGit.serve_file(slug, action, body, deliver) do
      {:error, :invalid_git_request} when action == :upload ->
        # A client may still want a commit that was unpublished after discovery.
        message = "ERR unavailable request, rediscover marketplace refs\n"
        length = Integer.to_string(byte_size(message) + 4, 16) |> String.pad_leading(4, "0")
        conn |> git_headers(action) |> send_resp(200, [length, message])

      {:error, _} = error ->
        failure(conn, error)

      sent ->
        sent
    end
  end

  defp git_headers(conn, action) do
    suffix = if action == :advertise, do: "advertisement", else: "result"

    conn
    |> put_resp_content_type("application/x-git-upload-pack-" <> suffix, nil)
    |> put_resp_header("cache-control", "no-store")
  end

  defp redirect_git(%{method: "GET"} = conn, slug) do
    conn
    |> put_status(:permanent_redirect)
    |> redirect(to: ~p"/marketplaces/#{slug}/info/refs?service=git-upload-pack")
  end

  defp redirect_git(conn, slug) do
    conn
    |> put_status(:permanent_redirect)
    |> redirect(to: ~p"/marketplaces/#{slug}/git-upload-pack")
  end

  defp registry_client?(nil), do: true
  defp registry_client?(client) when client in ["sigma", "synapsis"], do: true
  defp registry_client?(_), do: false

  defp scoped(release, slug),
    do: %{release | artifact_url: "/marketplaces/" <> slug <> release.artifact_url}

  defp failure(conn, {:error, reason}) do
    {status, code} =
      case reason do
        :not_found -> {404, "not_found"}
        :request_too_large -> {413, "request_too_large"}
        :invalid_git_request -> {400, "invalid_git_request"}
        :marketplace_too_large -> {409, "marketplace_too_large"}
        :git_unavailable -> {503, "git_unavailable"}
        :marketplace_busy -> {503, "marketplace_busy"}
        :git_timeout -> {504, "git_timeout"}
        _ -> {409, "marketplace_unavailable"}
      end

    conn |> put_status(status) |> json(%{error: %{code: code}})
  end
end
