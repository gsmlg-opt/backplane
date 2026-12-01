defmodule Backplane.Plugins.EnablementTest do
  use BackplanePlugins.DataCase, async: false

  alias Backplane.Plugins
  alias Backplane.Plugins.{MarketplaceGit, Marketplaces}

  defp package(name) do
    %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "$schema" => Backplane.PluginProtocol.Manifest.schema(),
          "name" => name
        })
    }
  end

  defp import_plugin(name, publisher) do
    {:ok, release} = Plugins.import_files(package(name), %{publisher: publisher})
    release
  end

  test "bulk status changes are idempotent and missing or malformed IDs roll back the selection" do
    first = import_plugin("one", "local").plugin_id
    second = import_plugin("two", "local").plugin_id

    for invalid <- [Ecto.UUID.generate(), "not-a-uuid"] do
      assert {:error, :not_found} = Plugins.set_enabled([first, second, invalid], false)
      assert Plugins.get_plugin(first).enabled
      assert Plugins.get_plugin(second).enabled
    end

    assert {:ok, 2} = Plugins.set_enabled([first, second, first], false)
    assert {:ok, 2} = Plugins.set_enabled([first, second], false)
    refute Plugins.get_plugin(first).enabled
    refute Plugins.get_plugin(second).enabled
    assert {:ok, 2} = Plugins.set_enabled([first, second], true)
    assert Plugins.get_plugin(first).enabled
    assert Plugins.get_plugin(second).enabled
  end

  test "disabling a source disables every member and blocks imports and catalog enablement" do
    {:ok, source} = Plugins.create_source(%{name: "upstream", url: "https://example.org/plugins"})
    attrs = %{source_id: source.id, identity: "source:#{source.id}/one"}
    {:ok, first} = Plugins.import_files(package("one"), attrs)

    {:ok, second} =
      Plugins.import_files(package("two"), %{attrs | identity: "source:#{source.id}/two"})

    local = import_plugin("local", "local")
    {:ok, _} = Plugins.publish_release(first.id)
    {:ok, _} = Marketplaces.create(%{slug: "team", release_ids: [first.id]})

    assert {:ok, _} = Plugins.update_source(source, %{enabled: false})
    refute Plugins.get_plugin(first.plugin_id).enabled
    refute Plugins.get_plugin(second.plugin_id).enabled
    assert Plugins.get_plugin(local.plugin_id).enabled
    assert {:ok, []} = Marketplaces.catalog("team")
    assert {:error, :not_found} = Plugins.resolve(first.plugin_id)
    assert {:error, :source_disabled} = Plugins.sync_source(source.id)
    assert {:error, :source_disabled} = Plugins.import_files(package("renamed"), attrs)

    assert {:error, :source_disabled} =
             Plugins.import_files(package("renamed"), Map.delete(attrs, :source_id))

    {:ok, _} = Plugins.set_enabled(local.plugin_id, false)
    assert {:error, :source_disabled} = Plugins.set_enabled(first.plugin_id, true)

    assert {:error, :source_disabled} =
             Plugins.set_enabled([local.plugin_id, first.plugin_id], true)

    refute Plugins.get_plugin(local.plugin_id).enabled

    assert {:ok, _} = Plugins.update_source(source, %{enabled: true})
    assert {:ok, _} = Plugins.import_files(package("renamed"), attrs)
    refute Plugins.get_plugin(first.plugin_id).enabled
    assert {:ok, %{enabled: true}} = Plugins.set_enabled(first.plugin_id, true)
    refute Plugins.get_plugin(second.plugin_id).enabled
    assert {:ok, [%{name: "one"}]} = Marketplaces.catalog("team")
  end

  test "deleting a source removes its packages, versions, selections and installations" do
    {:ok, source} = Plugins.create_source(%{name: "upstream", url: "https://example.org/plugins"})
    attrs = %{source_id: source.id, identity: "source:#{source.id}/one"}
    {:ok, first} = Plugins.import_files(package("one"), attrs)
    {:ok, next} = Plugins.import_files(package("renamed"), attrs)

    {:ok, second} =
      Plugins.import_files(package("two"), %{attrs | identity: "source:#{source.id}/two"})

    local = import_plugin("local", "local")
    {:ok, _} = Plugins.publish_release(first.id)
    {:ok, _} = Plugins.publish_release(next.id, "preview")
    {:ok, _} = Plugins.publish_release(local.id)
    {:ok, _} = Marketplaces.create(%{slug: "team", release_ids: [first.id, second.id, local.id]})
    {:ok, install} = Plugins.set_desired("synapsis:test", first.plugin_id, next.id)
    {:ok, _} = Plugins.report_installation(install.id, %{actual_release_id: first.id})
    {:ok, other_install} = Plugins.set_desired("synapsis:test", local.plugin_id, local.id)

    assert {:ok, _} = Plugins.delete_source(source)
    assert {:ok, _} = Plugins.delete_source(source)
    refute Plugins.get_source(source.id)
    refute Plugins.get_plugin(first.plugin_id)
    refute Plugins.get_plugin(second.plugin_id)
    refute Plugins.get_installation(install.id)
    for id <- [first.id, next.id, second.id], do: refute(Plugins.get_release(id))
    assert Enum.map(Plugins.list_channels(), & &1.release_id) == [local.id]
    assert Marketplaces.get_by_slug!("team").release_ids == [local.id]
    assert Plugins.get_installation(other_install.id)
    assert {:ok, _} = Plugins.resolve(local.plugin_id)

    assert {:error, :not_found} = Plugins.sync_source(source.id)
    assert {:error, :not_found} = Plugins.import_files(package("one"), attrs)

    assert {:error, :not_found} =
             Plugins.import_files(package("one"), Map.delete(attrs, :source_id))
  end

  test "shared bytes remain downloadable only through eligible publications" do
    first = import_plugin("one", "first")
    other = import_plugin("one", "second")
    digest = first.artifact_digest
    assert other.artifact_digest == digest
    {:ok, _} = Plugins.publish_release(first.id)
    {:ok, _} = Plugins.publish_release(other.id)
    {:ok, _} = Marketplaces.create(%{slug: "team", release_ids: [first.id]})
    {:ok, descriptors} = Marketplaces.catalog("team")
    {:ok, %{enabled: false}} = Plugins.set_enabled(first.plugin_id, false)

    assert {:ok, _} = Plugins.artifact_by_digest(digest)
    assert {:error, :not_found} = Plugins.artifact(first.plugin_id, first.id)
    assert {:error, :not_found} = Marketplaces.artifact_by_digest("team", digest)

    for agent <- ["codex", "cursor"] do
      assert {:error, :not_found} =
               MarketplaceGit.serve("team", agent, descriptors, :advertise, "")
    end

    {:ok, _} = Plugins.set_enabled(other.plugin_id, false)
    assert {:error, :not_found} = Plugins.artifact_by_digest(digest)
  end
end
