defmodule Backplane.Admin.PageController do
  use Backplane.Admin, :controller

  def admin(conn, _params) do
    redirect(conn, to: ~p"/dashboard/overview")
  end

  def not_found(conn, _params) do
    Plug.Conn.send_resp(conn, 404, dgettext("errors", "not found"))
  end

  def legacy_codex_catalog(conn, _params), do: redirect(conn, to: ~p"/llama/model-catalog")
  def legacy_embedding(conn, _params), do: redirect(conn, to: ~p"/llama/embedding")
  def legacy_audio(conn, _params), do: redirect(conn, to: ~p"/llama/audio")
  def legacy_plugin_sources(conn, _params), do: redirect(conn, to: ~p"/plugins/upstreams")
  def legacy_plugin_releases(conn, _params), do: redirect(conn, to: ~p"/plugins")
  def legacy_appearance(conn, _params), do: redirect(conn, to: ~p"/system/config/appearance")
  def legacy_proxies(conn, _params), do: redirect(conn, to: ~p"/system/config/proxies")
  def legacy_proxy_new(conn, _params), do: redirect(conn, to: ~p"/system/config/proxies/new")

  def legacy_proxy_edit(conn, %{"id" => id}),
    do: redirect(conn, to: ~p"/system/config/proxies/#{id}/edit")

  def legacy_openai(conn, %{"kind" => kind})
      when kind in ~w(decisions images speech transcription realtime) do
    redirect(conn, to: "/llama/openai/#{kind}")
  end

  def legacy_openai(conn, _params), do: not_found(conn, %{})
end
