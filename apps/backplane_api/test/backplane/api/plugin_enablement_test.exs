defmodule Backplane.Api.PluginEnablementTest do
  use Backplane.Api.ConnCase, async: false

  alias Backplane.Plugins
  alias Backplane.Plugins.Marketplaces

  test "disable and re-enable affect registry and Git reads while preserving assignments", %{
    conn: conn
  } do
    files = %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "$schema" => Backplane.PluginProtocol.Manifest.schema(),
          "name" => "demo"
        })
    }

    {:ok, stable} = Plugins.import_files(files)
    {:ok, _} = Plugins.publish_release(stable.id)
    {:ok, pin} = Plugins.import_files(Map.put(files, "asset.txt", "pinned"))
    {:ok, _} = Marketplaces.create(%{slug: "team", release_ids: [pin.id]})
    {:ok, assignment} = Plugins.set_desired("fixture", stable.plugin_id, stable.id)

    refs =
      Enum.map(
        ~w(codex cursor),
        &"/marketplaces/team/#{&1}.git/info/refs?service=git-upload-pack"
      )

    snapshots = Map.new(refs, &{&1, conn |> get(&1) |> response(200)})

    for enabled <- [false, true] do
      assert {:ok, %{enabled: ^enabled}} = Plugins.set_enabled(stable.plugin_id, enabled)

      assert %{"data" => [%{"enabled" => ^enabled}]} =
               conn |> get("/plugin-protocol/v1/plugins") |> json_response(200)

      for {base, release} <- [
            {"/plugin-protocol/v1", stable},
            {"/marketplaces/team/sigma/plugin-protocol/v1", pin},
            {"/marketplaces/team/synapsis/plugin-protocol/v1", pin}
          ] do
        %{"data" => catalog} = conn |> get(base <> "/catalog") |> json_response(200)
        assert Enum.map(catalog, & &1["release_id"]) == if(enabled, do: [release.id], else: [])
        status = if enabled, do: 200, else: 404

        assert conn
               |> get(base <> "/resolve", %{plugin_id: release.plugin_id})
               |> response(status)

        assert conn
               |> get(base <> "/resolve", %{plugin_id: release.plugin_id, release_id: release.id})
               |> response(status)

        assert conn |> get(base <> "/artifacts/" <> release.artifact_digest) |> response(status)
      end

      for {url, snapshot} <- snapshots do
        current = conn |> get(url) |> response(200)
        assert current == snapshot == enabled
      end

      market = Marketplaces.get_by_slug!("team")
      assert market.release_ids == [pin.id]
      [channel] = Plugins.list_channels()
      assert channel.release_id == stable.id

      assert {:ok, reported} =
               Plugins.report_installation(assignment.id, %{actual_release_id: stable.id})

      assert reported.desired_release_id == stable.id
    end
  end
end
