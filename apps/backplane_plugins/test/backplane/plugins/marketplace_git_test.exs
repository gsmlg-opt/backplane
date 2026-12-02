defmodule Backplane.Plugins.MarketplaceGitTest do
  use BackplanePlugins.DataCase, async: false

  alias Backplane.{Plugins, Repo}
  alias Backplane.Plugins.{MarketplaceGit, Marketplaces}

  @tag :tmp_dir
  test "Git fetch serves only pinned releases and preserves their executable bytes", %{
    tmp_dir: tmp_dir
  } do
    selected = candidate("one", "selected bytes")
    replacement = candidate("one", "different bytes")
    hidden = candidate("two", "hidden")
    {:ok, _} = Plugins.publish_release(replacement.id)
    {:ok, market} = Marketplaces.create(%{slug: "tools", release_ids: [selected.id]})
    {:ok, _} = Marketplaces.create(%{slug: "other", release_ids: [hidden.id]})
    {:ok, descriptors} = Marketplaces.catalog("tools")
    assert {:error, :not_found} = Plugins.artifact(selected.plugin_id, selected.id)

    assert {:ok, refs} = MarketplaceGit.serve("tools", descriptors, :advertise, "")
    assert {:ok, ^refs} = MarketplaceGit.serve("tools", descriptors, :advertise, "")
    assert <<"001e# service=git-upload-pack\n0000", _::binary>> = refs
    [_, head] = Regex.run(~r/([a-f0-9]{40}) HEAD\x00/, refs)
    {:ok, _} = Marketplaces.update(market, %{release_ids: [replacement.id]})
    {:ok, updated} = Marketplaces.catalog("tools")

    assert {:error, :not_found} =
             MarketplaceGit.serve("tools", descriptors, :advertise, "")

    assert {:ok, changed} = MarketplaceGit.serve("tools", updated, :advertise, "")
    refute changed == refs
    {:ok, _} = Marketplaces.update(market, %{release_ids: [selected.id]})

    want = "want " <> head <> "\n"
    length = (byte_size(want) + 4) |> Integer.to_string(16) |> String.pad_leading(4, "0")
    request = length <> want <> "00000009done\n"

    assert {:ok, <<"0008NAK\n", pack::binary>>} =
             MarketplaceGit.serve("tools", descriptors, :upload, request)

    assert <<"PACK", _::binary>> = pack

    repo = Path.join(tmp_dir, "snapshot.git")
    assert {_, 0} = System.cmd("git", ["init", "--quiet", "--bare", repo])
    pack_hash = binary_part(pack, byte_size(pack) - 20, 20) |> Base.encode16(case: :lower)
    path = Path.join([repo, "objects", "pack", "pack-#{pack_hash}.pack"])
    File.write!(path, pack)
    assert {_, 0} = System.cmd("git", ["-C", repo, "index-pack", path])

    assert {listing, 0} = System.cmd("git", ["-C", repo, "ls-tree", "-r", head])
    assert listing =~ "100755 blob"
    refute listing =~ hidden.plugin_id
    path = "plugins/" <> selected.plugin_id

    assert {"selected bytes", 0} =
             System.cmd("git", ["-C", repo, "show", head <> ":" <> path <> "/bin/run"])

    for {manifest, expected} <- [
          {".agents/plugins/marketplace.json", %{"source" => "local", "path" => "./" <> path}},
          {".cursor-plugin/marketplace.json", path},
          {".claude-plugin/marketplace.json", "./" <> path},
          {".grok-plugin/marketplace.json", %{"type" => "local", "path" => "./" <> path}},
          {".agy-plugin/marketplace.json", "./" <> path},
          {".sigma-plugin/marketplace.json", "./" <> path},
          {".synapsis-plugin/marketplace.json", "./" <> path}
        ] do
      assert {json, 0} = System.cmd("git", ["-C", repo, "show", head <> ":" <> manifest])

      assert %{"name" => "tools", "plugins" => [%{"name" => "one", "source" => ^expected}]} =
               Formata.JSON.decode!(json)
    end

    for manifest <-
          ~w(.codex-plugin .cursor-plugin .claude-plugin .grok-plugin .sigma-plugin .synapsis-plugin) do
      assert {json, 0} =
               System.cmd("git", ["-C", repo, "show", "#{head}:#{path}/#{manifest}/plugin.json"])

      assert %{"name" => "one"} = Formata.JSON.decode!(json)
    end

    assert {json, 0} =
             System.cmd("git", [
               "-C",
               repo,
               "show",
               "#{head}:#{path}/.antigravity-plugin/plugin.json"
             ])

    assert %{"name" => "one"} = Formata.JSON.decode!(json)
  end

  test "bounds negotiation input and preserves a portable name containing a period" do
    assert {:error, :request_too_large} =
             MarketplaceGit.serve("tools", [], :upload, :binary.copy("x", 1_048_577))

    release = candidate("with.dot", "content")
    {:ok, _} = Marketplaces.create(%{slug: "tools", release_ids: [release.id]})
    {:ok, descriptors} = Marketplaces.catalog("tools")

    assert {:ok, _} = MarketplaceGit.serve("tools", descriptors, :advertise, "")
  end

  test "scoped package downloads and Git snapshots both detect corrupted artifact bytes" do
    release = candidate("tools", "original")
    {:ok, _} = Marketplaces.create(%{slug: "team", release_ids: [release.id]})
    {:ok, descriptors} = Marketplaces.catalog("team")
    Repo.update!(Ecto.Changeset.change(release, artifact: "corrupted"))

    assert {:error, :integrity_mismatch} =
             Marketplaces.artifact_by_digest("team", release.artifact_digest)

    assert {:error, :integrity_mismatch} =
             MarketplaceGit.serve("team", descriptors, :advertise, "")
  end

  defp candidate(name, bytes) do
    files = %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "name" => name,
          "$schema" => Backplane.PluginProtocol.Manifest.schema()
        }),
      "bin/run" => bytes
    }

    {:ok, release} = Plugins.import_files(files, %{file_modes: %{"bin/run" => 0o755}})
    release
  end
end
