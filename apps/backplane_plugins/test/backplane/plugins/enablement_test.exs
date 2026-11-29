defmodule Backplane.Plugins.EnablementTest do
  use BackplanePlugins.DataCase, async: false

  alias Backplane.Plugins
  alias Backplane.Plugins.{MarketplaceGit, Marketplaces}

  defp import_plugin(name, publisher) do
    files = %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "$schema" => Backplane.PluginProtocol.Manifest.schema(),
          "name" => name
        })
    }

    {:ok, release} = Plugins.import_files(files, %{publisher: publisher})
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
