defmodule Backplane.Plugins.InstallationsTest do
  use BackplanePlugins.DataCase, async: false
  alias Backplane.Plugins
  alias Backplane.Plugins.Installations

  @target "client:managed"

  defp release(marker, attrs \\ %{}) do
    files = %{
      "plugin.json" =>
        Formata.JSON.encode!(%{
          "$schema" => "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
          "name" => "managed"
        }),
      "assets/example.txt" => marker
    }

    {:ok, r} = Plugins.import_files(files, attrs)
    {:ok, _} = Plugins.publish_release(r.id)
    r
  end

  defp receipt(i) do
    %{
      assignment_id: i.id,
      plugin_id: i.plugin_id,
      generation: i.generation,
      target: i.target,
      actual_enabled: true,
      actual_release_id: i.desired_release_id,
      status: "installed"
    }
  end

  test "A → B → A cannot confirm with the first A, even with the same release and target" do
    a = release("a")
    b = release("b")
    {:ok, first} = Plugins.set_desired(@target, a.plugin_id, a.id)
    assert first.generation == 1
    assert {:ok, ^first} = Plugins.set_desired(@target, a.plugin_id, a.id)

    assert {:ok, %{confirmed_generation: 1}} =
             Plugins.report_installation(first.id, receipt(first))

    {:ok, second} = Plugins.set_desired(@target, a.plugin_id, b.id)
    assert {:ok, observed} = Plugins.report_installation(second.id, %{actual_release_id: b.id})
    assert observed.actual_release_id == b.id
    refute observed.confirmed_generation
    {:ok, current} = Plugins.set_desired(@target, a.plugin_id, a.id)
    assert first.id == current.id
    assert current.generation == 3
    assert current.status == "pending"

    for obsolete <- [first, second] do
      assert {:error, :stale_assignment} =
               Plugins.report_installation(current.id, receipt(obsolete))
    end

    for key <- [:assignment_id, :plugin_id, :target] do
      assert {:error, :stale_assignment} =
               Plugins.report_installation(
                 current.id,
                 Map.put(receipt(current), key, Ecto.UUID.generate())
               )
    end

    assert {:error, :invalid_report} =
             Plugins.report_installation(current.id, %{receipt(current) | actual_release_id: b.id})

    assert {:error, :invalid_report} =
             Plugins.report_installation(current.id, %{receipt(current) | actual_enabled: false})

    for _ <- 1..2 do
      assert {:ok, %{confirmed_generation: 3, generation: 3}} =
               Plugins.report_installation(current.id, receipt(current))
    end

    assert {:ok, %{confirmed_generation: 3, status: "installed"}} =
             Plugins.report_installation(current.id, %{status: "failed"})
  end

  test "observations and failures do not imply confirmation, and disable works after withdrawal" do
    a = release("a")
    {:ok, first} = Plugins.set_desired(@target, a.plugin_id, a.id)

    {:ok, observed} =
      Plugins.report_installation(first.id, %{actual_release_id: a.id, actual_enabled: true})

    assert observed.actual_enabled
    refute observed.confirmed_generation
    {:ok, _} = Plugins.set_enabled(a.plugin_id, false)
    {:ok, stop} = Plugins.set_desired(@target, a.plugin_id, a.id, %{enabled: false})
    assert stop.generation == 2

    for status <- ["failed", "partial"] do
      assert {:ok, %{confirmed_generation: nil, status: ^status}} =
               Plugins.report_installation(stop.id, %{receipt(stop) | status: status})
    end

    assert {:ok, %{actual_release_id: nil, confirmed_generation: 2}} =
             Plugins.report_installation(stop.id, %{
               receipt(stop)
               | status: "absent",
                 actual_release_id: nil,
                 actual_enabled: false
             })

    assert {:error, :not_found} = Plugins.set_desired(@target, a.plugin_id, a.id)
    assert {:error, :stale_assignment} = Installations.revoke(first.id, first.generation)
  end

  test "a confirmed replacement supersedes outstanding revocations of prior assignments" do
    a = release("a")
    {:ok, first} = Plugins.set_desired(@target, a.plugin_id, a.id)
    {:ok, _} = Installations.revoke(first.id, first.generation)
    assert [revocation] = Installations.pending(@target)
    {:ok, new} = Plugins.set_desired(@target, a.plugin_id, a.id)
    refute new.id == first.id
    assert [^revocation] = Installations.pending(@target)
    assert {:ok, confirmed} = Plugins.report_installation(new.id, receipt(new))
    assert [] = Installations.pending(@target)
    assert {:error, :not_found} = Plugins.report_installation(first.id, receipt(first))
    assert {:error, :stale_assignment} = Plugins.report_installation(new.id, receipt(first))

    assert {:error, :stale_assignment} =
             Installations.acknowledge(
               first.id,
               %{
                 receipt(first)
                 | generation: revocation.generation,
                   actual_enabled: false,
                   status: "disabled"
               },
               @target
             )

    assert Plugins.get_installation(new.id) == confirmed
  end

  test "only explicit revocation persists work across cascading deletion" do
    for revoke <- [false, true] do
      {:ok, source} =
        Plugins.create_source(%{name: "upstream", url: "https://example.org/plugins"})

      a = release("v1", %{source_id: source.id, identity: "source:#{source.id}/managed"})
      {:ok, i} = Plugins.set_desired(@target, a.plugin_id, a.id)
      assert {:ok, _} = Plugins.delete_source(source, revoke: revoke)
      refute Plugins.get_installation(i.id)
      refute Plugins.get_plugin(i.plugin_id)
      assert Enum.map(Installations.pending(@target), & &1.id) == if(revoke, do: [i.id], else: [])
    end
  end
end
