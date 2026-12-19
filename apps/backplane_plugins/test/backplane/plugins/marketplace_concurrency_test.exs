defmodule Backplane.Plugins.MarketplaceConcurrencyTest do
  use ExUnit.Case, async: false

  alias Backplane.{Plugins, Repo}
  alias Backplane.Plugins.Marketplaces
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    {:ok, market} = Marketplaces.create(%{slug: "race-#{Ecto.UUID.generate()}"})
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Marketplaces.delete(market) end) end)
    %{market: market}
  end

  defp source do
    {:ok, source} =
      Plugins.create_source(%{
        name: "race-#{Ecto.UUID.generate()}",
        url: "https://example.org/plugins"
      })

    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Plugins.delete_source(source) end) end)
    source
  end

  defp release(source, name, bytes) do
    files = %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "$schema" => Backplane.PluginProtocol.Manifest.schema(),
          "name" => name
        }),
      "assets/data" => bytes
    }

    {:ok, release} =
      Plugins.import_files(files, %{source_id: source.id, identity: "source:#{source.id}/#{name}"})

    release
  end

  defp race(previews) do
    caller = self()

    tasks =
      for preview <- previews do
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
            send(caller, {:ready, pid})

            receive do
              :go -> Marketplaces.apply_change(preview)
            after
              5_000 -> raise "second editor did not arrive"
            end
          end)
        end)
      end

    assert_receive {:ready, first}, 5_000
    assert_receive {:ready, second}, 5_000
    refute first == second
    Enum.each(tasks, &send(&1.pid, :go))
    Task.await_many(tasks, 10_000)
  end

  test "independent connections retain both edits when only the market lock is shared", %{
    market: market
  } do
    one = release(source(), "first", "one")
    two = release(source(), "second", "two")
    editor = Marketplaces.editor(market)
    {:ok, left} = Marketplaces.preview_selection(editor, %{one.plugin_id => one.id})
    {:ok, right} = Marketplaces.preview_selection(editor, %{two.plugin_id => two.id})
    assert [{:ok, _}, {:ok, _}] = race([left, right])

    assert Enum.sort(Marketplaces.get_by_slug!(market.slug).release_ids) ==
             Enum.sort([one.id, two.id])
  end

  test "only one concurrent selection wins a previously empty slot", %{market: market} do
    source = source()
    one = release(source, "first", "one")
    two = release(source, "first", "two")
    editor = Marketplaces.editor(market)
    {:ok, left} = Marketplaces.preview_selection(editor, %{one.plugin_id => one.id})
    {:ok, right} = Marketplaces.preview_selection(editor, %{two.plugin_id => two.id})
    assert [{:error, {:conflict, _}}, {:ok, saved}] = Enum.sort(race([left, right]))
    assert [selected] = saved.release_ids
    assert selected in [one.id, two.id]
    assert Marketplaces.get_by_slug!(market.slug).release_ids == [selected]
  end
end
