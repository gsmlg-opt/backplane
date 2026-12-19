defmodule Backplane.Api.MarketplaceGitHTTPTest do
  use Backplane.Api.ConnCase, async: false
  alias Backplane.PluginProtocol.Manifest
  alias Backplane.Plugins
  alias Backplane.Plugins.Marketplaces

  test "a revoked credential cannot receive an already cached tree", %{conn: conn} do
    {:ok, client, token} =
      Backplane.Clients.issue_client(%{name: "reader", scopes: ["plugin::read"]})

    reader = put_req_header(conn, "authorization", "Bearer " <> token)
    refs = "/marketplaces/backplane/info/refs?service=git-upload-pack"
    assert reader |> get(refs) |> response(200)

    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:backplane, :plugins, :marketplace_git, :rank],
        &__MODULE__.revoke/4,
        {self(), client}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    assert reader |> get(refs) |> response(401)
    assert_received :revoked
  end

  def revoke(_, _, _, {owner, client}) when self() == owner do
    if Process.put(:rank_seen, true) do
      {:ok, _} = Backplane.Clients.revoke_client_token(client)
      send(owner, :revoked)
    end
  end

  def revoke(_, _, _, _), do: :ok

  @tag :tmp_dir
  test "real Git clones, rediscovers a replacement, and rolls back over smart HTTP", %{
    conn: conn,
    tmp_dir: tmp_dir
  } do
    endpoint =
      start_supervised!(
        {Gaoxy.HTTP, plug: {Backplane.Api.Endpoint, []}, ip: {127, 0, 0, 1}, port: 0}
      )

    %{local: {:ok, {_, port}}} = Gaoxy.info(endpoint, :http)
    first = candidate("release A")
    second = candidate("release B")
    {:ok, market} = Marketplaces.create(%{slug: "tools", release_ids: [first.id]})
    path = "plugins/#{first.plugin_id}/bin/run"
    checkout = Path.join(tmp_dir, "checkout")
    url = "http://127.0.0.1:#{port}/marketplaces/tools"

    git(["clone", "--quiet", url, checkout])
    head = git(["-C", checkout, "rev-parse", "HEAD"]) |> String.trim()
    assert File.read!(Path.join(checkout, path)) == "release A"
    assert git(["-C", checkout, "ls-tree", head, path]) =~ "100755 blob"

    {:ok, market} = Marketplaces.update(market, %{release_ids: [second.id]})

    stale =
      conn
      |> put_req_header("content-type", "application/x-git-upload-pack-request")
      |> post("/marketplaces/tools/git-upload-pack", "0032want " <> head <> "\n00000009done\n")

    assert <<_::binary-size(4), "ERR ", _::binary>> = response(stale, 200)

    git(["-C", checkout, "fetch", "--quiet", "origin"])
    assert git(["-C", checkout, "show", "origin/main:" <> path]) == "release B"
    assert git(["-C", checkout, "ls-tree", "origin/main", path]) =~ "100755 blob"

    {:ok, _} = Marketplaces.update(market, %{release_ids: [first.id]})
    git(["-C", checkout, "fetch", "--quiet", "origin"])
    assert git(["-C", checkout, "show", "origin/main:" <> path]) == "release A"
    assert String.trim(git(["-C", checkout, "rev-parse", "origin/main"])) == head
  end

  defp git(args) do
    env = [
      {"GIT_CONFIG_NOSYSTEM", "1"},
      {"GIT_CONFIG_GLOBAL", "/dev/null"},
      {"GIT_TERMINAL_PROMPT", "0"},
      {"NO_PROXY", "127.0.0.1"},
      {"no_proxy", "127.0.0.1"}
    ]

    assert {output, 0} =
             System.cmd("git", ["-c", "core.hooksPath=/dev/null" | args],
               env: env,
               stderr_to_stdout: true
             )

    output
  end

  defp candidate(content) do
    files = %{
      "plugin.json" => Formata.JSON.encode!(%{"$schema" => Manifest.schema(), "name" => "demo"}),
      "bin/run" => content
    }

    {:ok, release} = Plugins.import_files(files, %{file_modes: %{"bin/run" => 0o755}})
    release
  end
end
