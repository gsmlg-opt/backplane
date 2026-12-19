defmodule Backplane.Plugins.DiscoveryTest do
  use BackplanePlugins.DataCase, async: false

  alias Backplane.Plugins
  alias Backplane.PluginProtocol.Archive

  defmodule CountingGit do
    def snapshot_with_metadata(url, ref, opts) do
      send(Keyword.fetch!(opts, :observer), {:snapshot, Keyword.get(opts, :paths)})
      Backplane.Plugins.Git.snapshot_with_metadata(url, ref, opts)
    end

    def snapshots_with_metadata(url, ref, paths, opts) do
      send(Keyword.fetch!(opts, :observer), {:batch, ref, paths})
      Backplane.Plugins.Git.snapshots_with_metadata(url, ref, paths, opts)
    end
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: directory} do
    git!(directory, ["init", "--quiet"])
    git!(directory, ["config", "user.name", "Plugin discovery"])
    git!(directory, ["config", "user.email", "plugins@example.test"])
    git!(directory, ["config", "uploadpack.allowFilter", "true"])
    git!(directory, ["config", "uploadpack.allowAnySHA1InWant", "true"])
    write_plugin(directory, "one", "first")
    write_plugin(directory, "two", "second")
    write_index(directory, ["one", "two"])
    File.ln_s!("/nonexistent", Path.join(directory, "unrelated-link"))
    commit = commit!(directory)

    {:ok, source} =
      Plugins.create_source(%{
        name: "marketplace",
        url: directory,
        kind: "marketplace",
        auto_publish: true
      })

    {:ok, directory: directory, source: source, commit: commit}
  end

  test "each sync pins the catalog revision and imports all entries including later additions",
       %{source: source, directory: directory, commit: commit} do
    assert {:ok, %{releases: first, diagnostics: []}} =
             Plugins.sync_source(source.id,
               allow_local: true,
               adapter: CountingGit,
               observer: self()
             )

    assert_received {:snapshot,
                     [
                       ".agents/plugins/marketplace.json",
                       ".cursor-plugin/marketplace.json",
                       ".claude-plugin/marketplace.json",
                       ".grok-plugin/marketplace.json",
                       ".agy-plugin/marketplace.json",
                       ".sigma-plugin/marketplace.json",
                       ".synapsis-plugin/marketplace.json"
                     ]}

    assert_received {:batch, ^commit, ["plugins/one", "plugins/two"]}
    assert Enum.map(first, & &1.manifest["name"]) == ["one", "two"]

    assert Enum.all?(
             first,
             &(&1.source_commit == commit and &1.provenance["catalog_commit"] == commit)
           )

    write_plugin(directory, "three", "new")
    write_index(directory, ["one", "two", "three"])
    newer = commit!(directory)

    assert {:ok, %{releases: releases, diagnostics: []}} =
             Plugins.sync_source(source.id, allow_local: true)

    assert Enum.map(releases, & &1.manifest["name"]) == ["one", "two", "three"]
    assert Enum.all?(releases, &(&1.source_commit == newer))
  end

  test "the same commit reuses only successfully validated entries and reapplies publication",
       %{source: source, commit: commit} do
    opts = [allow_local: true, adapter: CountingGit, observer: self()]
    assert {:ok, %{releases: first}} = Plugins.sync_source(source.id, opts)
    assert_received {:batch, ^commit, _}

    original = hd(first)
    alternate_files = %{"plugin.json" => original.raw_manifest, "assets/marker" => "alternate"}

    {:ok, alternate} =
      Plugins.import_files(alternate_files, %{
        identity: "source:#{source.id}/one",
        source_id: source.id,
        source_commit: "alternate"
      })

    assert {:ok, _} = Plugins.publish_release(alternate.id)
    assert {:ok, before} = Plugins.resolve(original.plugin_id)
    assert before.release_id == alternate.id

    assert {:ok, %{releases: second}} = Plugins.sync_source(source.id, opts)
    refute_received {:batch, ^commit, _}
    assert Enum.map(first, & &1.id) == Enum.map(second, & &1.id)
    assert {:ok, selected} = Plugins.resolve(original.plugin_id)
    assert selected.release_id == original.id

    {:ok, _} = Plugins.update_source(source, %{name: "changed"})
    assert {:ok, %{releases: third}} = Plugins.sync_source(source.id, opts)
    assert_received {:batch, ^commit, _}
    assert Enum.map(first, & &1.id) == Enum.map(third, & &1.id)
  end

  test "the agents index takes precedence and a Claude marketplace is discovered as a fallback",
       %{
         source: source,
         directory: directory
       } do
    native_dir = Path.join(directory, ".claude-plugin")
    File.mkdir_p!(native_dir)

    File.write!(
      Path.join(native_dir, "marketplace.json"),
      Formata.JSON.encode!(%{
        "name" => "compat",
        "plugins" => [%{"name" => "two", "source" => "./plugins/two"}]
      })
    )

    commit!(directory)

    assert {:ok, %{releases: [_, _], diagnostics: []}} =
             Plugins.sync_source(source.id, allow_local: true)

    File.rm!(Path.join(directory, ".agents/plugins/marketplace.json"))
    commit!(directory)

    assert {:ok, %{releases: [release], diagnostics: []}} =
             Plugins.sync_source(source.id, allow_local: true)

    assert release.manifest["name"] == "two"
  end

  test "a symlink inside one package is omitted and the other packages still import", %{
    source: source,
    directory: directory
  } do
    File.ln_s!("/nonexistent", Path.join(directory, "plugins/two/disallowed-link"))
    commit!(directory)

    assert {:ok, %{releases: releases, diagnostics: [], source: synced}} =
             Plugins.sync_source(source.id, allow_local: true)

    assert Enum.map(releases, & &1.manifest["name"]) |> Enum.sort() == ["one", "two"]
    two = Enum.find(releases, &(&1.manifest["name"] == "two"))
    assert {:ok, files} = Archive.unpack(two.artifact)
    refute Map.has_key?(files, "disallowed-link")
    assert synced.status == "synced"
  end

  test "duplicate keys isolate the ambiguous entries without hiding valid plugins",
       %{source: source, directory: directory} do
    write_index(directory, ["one", "one", "two"])
    commit!(directory)

    assert {:ok, %{releases: [release], diagnostics: diagnostics}} =
             Plugins.sync_source(source.id, allow_local: true)

    assert release.manifest["name"] == "two"
    assert Enum.map(diagnostics, & &1["entry"]) == ["entry:0", "entry:1"]
    assert Enum.all?(diagnostics, &(&1["message"] == "ambiguous_marketplace_entry"))
  end

  test "source edits use current configuration and oversized catalogs preserve prior releases",
       %{source: source, directory: directory, commit: commit} do
    assert {:ok, %{releases: releases}} = Plugins.sync_source(source.id, allow_local: true)
    {:ok, pinned} = Plugins.update_source(source, %{ref: commit})
    {:ok, edited} = Plugins.update_source(source, %{name: "renamed"})
    assert edited.ref == pinned.ref

    {:ok, moved} = Plugins.update_source(source, %{ref: "HEAD", path: "new-index.json"})
    File.write!(Path.join(directory, "new-index.json"), String.duplicate("x", 2_097_153))
    commit!(directory)
    assert {:error, :snapshot_too_large} = Plugins.sync_source(moved.id, allow_local: true)
    assert Plugins.get_source(source.id).source_commit == commit
    assert Enum.all?(releases, &Plugins.get_release(&1.id))
  end

  defp write_plugin(directory, name, marker) do
    root = Path.join(directory, "plugins/" <> name)
    File.mkdir_p!(Path.join(root, "assets"))

    File.write!(
      Path.join(root, "plugin.json"),
      Formata.JSON.encode!(%{
        "$schema" => Backplane.PluginProtocol.Manifest.schema(),
        "name" => name
      })
    )

    File.write!(Path.join(root, "assets/marker"), marker)
  end

  defp write_index(directory, names),
    do:
      write_index_entries(
        directory,
        Enum.map(
          names,
          &%{
            "name" => &1,
            "description" => "Plugin " <> &1,
            "source" => %{"source" => "local", "path" => "./plugins/" <> &1}
          }
        )
      )

  defp write_index_entries(directory, entries) do
    File.mkdir_p!(Path.join(directory, ".agents/plugins"))

    File.write!(
      Path.join(directory, ".agents/plugins/marketplace.json"),
      Formata.JSON.encode!(%{"name" => "discovery", "plugins" => entries})
    )
  end

  defp commit!(directory) do
    git!(directory, ["add", "--force", "."])
    git!(directory, ["commit", "--quiet", "-m", "Fixture update"])
    git!(directory, ["rev-parse", "HEAD"]) |> String.trim()
  end

  defp git!(directory, args) do
    {output, 0} = System.cmd("git", ["-C", directory | args], stderr_to_stdout: true)
    output
  end
end
