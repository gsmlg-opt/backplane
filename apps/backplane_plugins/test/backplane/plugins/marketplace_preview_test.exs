defmodule Backplane.Plugins.MarketplacePreviewTest do
  use BackplanePlugins.DataCase, async: false

  alias Backplane.Plugins
  alias Backplane.Plugins.{Installations, Marketplaces}
  alias Backplane.Plugins.MarketplaceGit.Selection
  alias Backplane.PubSubBroadcaster

  defp candidate(name, bytes, attrs \\ %{}) do
    files = %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "$schema" => Backplane.PluginProtocol.Manifest.schema(),
          "name" => name
        }),
      "assets/data" => bytes
    }

    {:ok, release} = Plugins.import_files(files, attrs)
    release
  end

  defp source do
    {:ok, source} = Plugins.create_source(%{name: "Upstream", url: "https://example.org/toolkit"})
    source
  end

  defp setup_peers do
    upstream = source()
    remote = candidate("same", "upstream", %{publisher: "remote", source_id: upstream.id})
    local = candidate("same", "local")

    {:ok, market} =
      Marketplaces.update(Marketplaces.backplane!(), %{release_ids: [remote.id, local.id]})

    {upstream, local, remote, market}
  end

  test "automatic selection advances catalog, artifacts and Git without moving exact releases or channels" do
    first = candidate("one", "first")
    {:ok, _} = Plugins.publish_release(first.id)
    {:ok, _} = Marketplaces.create(%{slug: "fixed", release_ids: [first.id]})
    editor = Marketplaces.editor(Marketplaces.backplane!())
    {:ok, preview} = Marketplaces.preview_selection(editor, %{first.plugin_id => "latest"})
    assert {:ok, saved} = Marketplaces.apply_change(preview)
    assert [%{follow_latest: true}] = saved.entries
    assert {:ok, old_key, [old]} = Selection.current("backplane")
    assert old.release_id == first.id

    second = candidate("one", "second")
    assert candidate("one", "first").id == first.id
    candidate("unselected", "third")

    assert {:ok, [%{release_id: latest_id, published_at: nil}]} =
             Marketplaces.catalog("backplane")

    assert latest_id == second.id
    assert {:ok, new_key, [new]} = Selection.current("backplane")
    refute new_key == old_key
    assert new.release_id == latest_id
    assert [%{slug: "backplane", state: :active}] = Marketplaces.release_states([latest_id])
    assert [%{slug: "fixed", state: :active}] = Marketplaces.release_states([first.id])
    assert Marketplaces.get_by_slug!("fixed").release_ids == [first.id]
    assert {:ok, %{release_id: stable}} = Plugins.resolve(first.plugin_id)
    assert stable == first.id

    assert {:error, :not_found} =
             Marketplaces.artifact_by_digest("backplane", first.artifact_digest, first.id)

    assert {:ok, bytes} =
             Marketplaces.artifact_by_digest("backplane", second.artifact_digest, latest_id)

    assert bytes == second.artifact
    assert {:ok, cleared} = Marketplaces.update(Marketplaces.backplane!(), %{release_ids: []})
    assert cleared.entries == []
  end

  test "automatic previews recheck the latest release and detect policy-only conflicts" do
    first = candidate("one", "first")
    editor = Marketplaces.editor(Marketplaces.backplane!())
    selected = %{first.plugin_id => "latest"}

    assert {:error, :invalid_selection} =
             Marketplaces.preview_selection(editor, %{Ecto.UUID.generate() => "latest"})

    {:ok, preview} = Marketplaces.preview_selection(editor, selected)
    second = candidate("one", "second")
    assert {:error, {:conflict, refreshed}} = Marketplaces.apply_change(preview)
    assert [%{release_id: new_id}] = refreshed.pins
    assert new_id == second.id
    assert {:error, {:conflict, _}} = Marketplaces.apply_change(refreshed)

    editor = Marketplaces.editor(Marketplaces.backplane!())
    {:ok, automatic} = Marketplaces.preview_selection(editor, selected)
    {:ok, market} = Marketplaces.apply_change(automatic)
    editor = Marketplaces.editor(market)
    assert editor.selected == selected
    {:ok, remove} = Marketplaces.preview_selection(editor, %{})
    {:ok, fix} = Marketplaces.preview_selection(editor, %{second.plugin_id => second.id})
    assert [%{kind: :mode_changed}] = fix.changes
    assert {:ok, _} = Marketplaces.apply_change(fix)
    assert {:error, {:conflict, stale}} = Marketplaces.apply_change(remove)
    assert {:error, {:conflict, _}} = Marketplaces.apply_change(stale)
    candidate("one", "third")
    assert Marketplaces.backplane!().release_ids == [second.id]
  end

  test "disabled automatic selections stay hidden and resume with the latest candidate" do
    first = candidate("one", "first")
    editor = Marketplaces.editor(Marketplaces.backplane!())
    {:ok, preview} = Marketplaces.preview_selection(editor, %{first.plugin_id => "latest"})
    {:ok, _} = Marketplaces.apply_change(preview)
    {:ok, _} = Plugins.set_enabled(first.plugin_id, false)
    next = candidate("one", "second")
    assert {:ok, []} = Marketplaces.catalog("backplane")
    assert [%{state: :disabled}] = Marketplaces.release_states([next.id])
    editor = Marketplaces.editor(Marketplaces.backplane!())
    assert editor.selected == %{}

    assert {:error, :invalid_selection} =
             Marketplaces.preview_selection(editor, %{first.plugin_id => "latest"})

    {:ok, _} = Plugins.set_enabled(first.plugin_id, true)
    assert {:ok, [%{release_id: id}]} = Marketplaces.catalog("backplane")
    assert id == next.id
  end

  test "stale editors merge unrelated edits and reject the same selection, including a stale empty submission" do
    one = candidate("one", "first")
    later = candidate("one", "second")
    two = candidate("two", "other")
    market = Marketplaces.backplane!()
    editor = Marketplaces.editor(market)
    {:ok, first} = Marketplaces.preview_selection(editor, %{one.plugin_id => one.id})
    {:ok, same} = Marketplaces.preview_selection(editor, %{later.plugin_id => later.id})
    {:ok, unrelated} = Marketplaces.preview_selection(editor, %{two.plugin_id => two.id})
    {:ok, empty} = Marketplaces.preview_selection(editor, %{})
    assert {:selection, _, [%{from: nil, to: id}], false} = first.action
    assert id == one.id
    assert [%{kind: :added}] = first.changes
    assert {:ok, _} = Marketplaces.apply_change(first)
    assert {:error, {:conflict, stale}} = Marketplaces.apply_change(same)
    assert hd(stale.current).release_id == one.id
    assert {:error, {:conflict, _}} = Marketplaces.apply_change(stale)
    assert {:error, {:conflict, _}} = Marketplaces.apply_change(empty)
    assert {:error, {:conflict, _}} = Marketplaces.update(market, %{release_ids: [two.id]})
    assert {:ok, saved} = Marketplaces.apply_change(unrelated)
    assert Enum.sort(saved.release_ids) == Enum.sort([one.id, two.id])
    assert {:ok, [_, _] = market_only} = Marketplaces.catalog("backplane")
    assert Enum.all?(market_only, &is_nil(&1.published_at))
    assert Plugins.catalog().data == []
  end

  test "an unchanged pin on a stale page cannot overwrite another version" do
    first = candidate("one", "v1")
    replacement = candidate("one", "v2")
    other = candidate("other", "v1")
    {:ok, market} = Marketplaces.update(Marketplaces.backplane!(), %{release_ids: [first.id]})
    ids = [first.plugin_id, other.plugin_id]
    assert {:ok, _} = Marketplaces.update_selection(market, [replacement.id], ids)
    assert {:ok, saved} = Marketplaces.update_selection(market, [first.id, other.id], ids)
    assert Enum.sort(saved.release_ids) == Enum.sort([replacement.id, other.id])
    assert {:error, {:conflict, _}} = Marketplaces.update_selection(market, [], ids)
  end

  test "a release rename changes scope by its manifest while a version change retains the name" do
    one = candidate("one", "a", %{identity: "local/one"})
    two = candidate("one", "b", %{identity: "local/one"})
    renamed = candidate("renamed", "c", %{identity: "local/one"})
    {:ok, market} = Marketplaces.update(Marketplaces.backplane!(), %{release_ids: [one.id]})
    editor = Marketplaces.editor(market)
    assert {:ok, version} = Marketplaces.preview_selection(editor, %{one.plugin_id => two.id})
    assert [%{kind: :version_changed, name: "one"}] = version.changes
    assert {:ok, rename} = Marketplaces.preview_selection(editor, %{one.plugin_id => renamed.id})
    assert [%{kind: :removed, name: "one"}, %{kind: :added, name: "renamed"}] = rename.changes
    assert {:ok, _} = Marketplaces.apply_change(rename)
    assert {:ok, [%{name: "renamed"}]} = Marketplaces.catalog("backplane")
    assert {:error, {:conflict, _}} = Marketplaces.apply_change(version)
  end

  test "priority and availability previews match distribution and protect peer changes" do
    {upstream, local, remote, market} = setup_peers()
    editor = Marketplaces.editor(market)

    assert {:ok, outdated} =
             Marketplaces.preview_selection(editor, %{remote.plugin_id => remote.id})

    assert [%{kind: :source_changed}] = outdated.changes
    assert [%{state: :standby}] = Marketplaces.release_states([remote.id])
    assert {:ok, priority} = Marketplaces.preview_change({:source, upstream, %{priority: 0}})
    assert [%{kind: :source_changed, before: old, after: new}] = priority.changes
    assert old.release_id == local.id
    assert new.release_id == remote.id
    assert {:ok, changed} = Marketplaces.apply_change(priority)
    assert {:ok, [%{release_id: winner}]} = Marketplaces.catalog("backplane")
    assert winner == remote.id
    assert {:error, {:conflict, _}} = Marketplaces.apply_change(outdated)
    assert {:error, :stale_source} = Marketplaces.preview_change({:delete_source, upstream})
    assert {:ok, pause} = Marketplaces.preview_change({:source, changed, %{enabled: false}})
    assert [%{state: :active}, %{state: :disabled}] = pause.pins
    assert {:ok, disabled} = Marketplaces.apply_change(pause)
    assert [%{state: :disabled}] = Marketplaces.release_states([remote.id])

    assert {:error, :source_disabled} =
             Marketplaces.preview_change({:plugins, remote.plugin_id, true})

    assert {:ok, resume} = Marketplaces.preview_change({:source, disabled, %{enabled: true}})
    assert resume.changes == []
    assert {:ok, _} = Marketplaces.apply_change(resume)
    assert {:ok, enable} = Marketplaces.preview_change({:plugins, [remote.plugin_id], true})
    assert [%{kind: :source_changed}] = enable.changes
    assert {:ok, 1} = Marketplaces.apply_change(enable)
    assert [%{state: :active}] = Marketplaces.release_states([remote.id])

    assert {:error, :not_found} =
             Marketplaces.artifact_by_digest("backplane", local.artifact_digest, local.id)
  end

  test "bulk and source deletion previews include assignments and refuse unreviewed cascades" do
    {upstream, local, remote, _market} = setup_peers()
    {:ok, _} = Plugins.publish_release(remote.id)
    {:ok, _} = Marketplaces.create(%{slug: "extra", release_ids: [remote.id]})
    {:ok, placement} = Plugins.set_desired("synapsis:alpha", remote.plugin_id, remote.id)

    assert {:ok, bulk} =
             Marketplaces.preview_change({:plugins, [local.plugin_id, remote.plugin_id], false})

    assert Enum.all?(bulk.changes, &(&1.kind == :removed))
    assert bulk.markets == ["backplane", "extra"]
    assert [%{id: assignment}] = bulk.assignments
    assert assignment == placement.id
    assert {:ok, removal} = Marketplaces.preview_change({:delete_source, upstream})
    assert [%{slug: "extra", kind: :removed}] = removal.changes
    {:ok, _} = Plugins.set_desired("synapsis:beta", remote.plugin_id, remote.id)
    assert {:error, {:conflict, _}} = Marketplaces.apply_change(bulk)
    assert {:error, {:conflict, refreshed}} = Marketplaces.apply_change(removal)
    assert Plugins.get_plugin(remote.plugin_id)
    assert length(refreshed.assignments) == 2
    assert {:ok, _} = Marketplaces.apply_change(refreshed, revoke: true)
    assert {:ok, []} = Marketplaces.catalog("extra")
    assert length(Installations.revocations(plugin_id: remote.plugin_id)) == 2
    assert Marketplaces.backplane!().release_ids == [local.id]
  end

  test "deletion must be reviewed again when an assignment returns to its original release" do
    {upstream, _local, first, _market} = setup_peers()
    next = candidate("same", "second", %{publisher: "remote", source_id: upstream.id})
    {:ok, _} = Plugins.publish_release(first.id)
    {:ok, _} = Plugins.publish_release(next.id)
    target = "synapsis:alpha"

    {:ok, original} = Plugins.set_desired(target, first.plugin_id, first.id)
    {:ok, removal} = Marketplaces.preview_change({:delete_source, upstream})
    {:ok, _} = Plugins.set_desired(target, first.plugin_id, next.id)
    {:ok, latest} = Plugins.set_desired(target, first.plugin_id, first.id)
    assert latest.id == original.id
    assert latest.generation == original.generation + 2

    assert {:error, {:conflict, refreshed}} = Marketplaces.apply_change(removal)
    assert [%{generation: generation}] = refreshed.assignments
    assert generation == latest.generation
    assert Plugins.get_source(upstream.id)
    assert Installations.pending(target) == []
    assert {:ok, _} = Marketplaces.apply_change(refreshed, revoke: true)
    assert [revocation] = Installations.pending(target)
    assert revocation.generation == latest.generation + 1
  end

  test "a failed comparison emits no marketplace change" do
    one = candidate("one", "one")
    two = candidate("one", "two")
    editor = Marketplaces.editor(Marketplaces.backplane!())
    {:ok, old} = Marketplaces.preview_selection(editor, %{one.plugin_id => one.id})
    {:ok, latest} = Marketplaces.preview_selection(editor, %{one.plugin_id => two.id})
    :ok = PubSubBroadcaster.subscribe(PubSubBroadcaster.marketplaces_topic())
    assert {:ok, _} = Marketplaces.apply_change(latest)
    assert_receive {:marketplaces_changed, ["backplane"]}
    assert {:error, {:conflict, _}} = Marketplaces.apply_change(old)
    refute_received {:marketplaces_changed, _}
  end
end
