defmodule Backplane.Api.MarketplaceController do
  @moduledoc "Read-only distribution of a marketplace's pinned releases."
  use Backplane.Api, :controller
  alias Backplane.Api.PluginController
  alias Backplane.Plugins.{MarketplaceGit, Marketplaces}

  def catalog(conn, %{"client" => client, "slug" => slug}) when client in ["sigma", "synapsis"] do
    with {:ok, releases} <- Marketplaces.catalog(slug) do
      json(conn, %{data: Enum.map(releases, &scoped(&1, slug, client)), next_cursor: nil})
    else
      error -> failure(conn, error)
    end
  end

  def catalog(conn, _), do: failure(conn, {:error, :not_found})

  def resolve(conn, %{"slug" => slug, "client" => client} = params)
      when client in ["sigma", "synapsis"] do
    with id when is_binary(id) <- params["plugin_id"],
         release_id when is_nil(release_id) or is_binary(release_id) <- params["release_id"],
         {:ok, releases} <- Marketplaces.catalog(slug),
         release when not is_nil(release) <-
           Enum.find(
             releases,
             &(&1.plugin_id == id and (is_nil(release_id) or &1.release_id == release_id))
           ) do
      json(conn, scoped(release, slug, client))
    else
      _ -> failure(conn, {:error, :not_found})
    end
  end

  def resolve(conn, _), do: failure(conn, {:error, :not_found})

  def artifact(conn, %{"client" => client, "slug" => slug, "digest" => digest})
      when client in ["sigma", "synapsis"] do
    PluginController.artifact_response(
      conn,
      digest,
      Marketplaces.artifact_by_digest(slug, digest)
    )
  end

  def artifact(conn, _), do: failure(conn, {:error, :not_found})

  def advertise(conn, %{"repository" => repo, "service" => "git-upload-pack"}),
    do: git(conn, repo, :advertise, "")

  def advertise(conn, _), do: failure(conn, {:error, :not_found})

  def upload(conn, %{"repository" => repo}) do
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

  def legacy_git(%{method: "GET"} = conn, %{
        "slug" => slug,
        "client" => client,
        "service" => "git-upload-pack"
      })
      when client in ["codex.git", "cursor.git"] do
    conn
    |> put_status(:permanent_redirect)
    |> redirect(to: ~p"/marketplaces/#{slug <> ".git"}/info/refs?service=git-upload-pack")
  end

  def legacy_git(%{method: "POST"} = conn, %{"slug" => slug, "client" => client})
      when client in ["codex.git", "cursor.git"] do
    conn
    |> put_status(:permanent_redirect)
    |> redirect(to: ~p"/marketplaces/#{slug <> ".git"}/git-upload-pack")
  end

  def legacy_git(conn, _), do: failure(conn, {:error, :not_found})

  defp git(conn, repo, action, body) do
    with ".git" <- Path.extname(repo),
         slug = String.replace_suffix(repo, ".git", ""),
         {:ok, descriptors} <- Marketplaces.catalog(slug),
         {:ok, response} <- MarketplaceGit.serve(slug, descriptors, action, body) do
      suffix = if action == :advertise, do: "advertisement", else: "result"

      conn
      |> put_resp_content_type("application/x-git-upload-pack-" <> suffix, nil)
      |> put_resp_header("cache-control", "no-store")
      |> send_resp(200, response)
    else
      {:error, _} = error -> failure(conn, error)
      _ -> failure(conn, {:error, :not_found})
    end
  end

  defp scoped(release, slug, client),
    do: %{
      release
      | artifact_url: "/marketplaces/" <> slug <> "/" <> client <> release.artifact_url
    }

  defp failure(conn, {:error, reason}) do
    {status, code} =
      case reason do
        :not_found -> {404, "not_found"}
        :request_too_large -> {413, "request_too_large"}
        :invalid_git_request -> {400, "invalid_git_request"}
        :marketplace_too_large -> {409, "marketplace_too_large"}
        :git_unavailable -> {503, "git_unavailable"}
        _ -> {409, "marketplace_unavailable"}
      end

    conn |> put_status(status) |> json(%{error: %{code: code}})
  end
end
