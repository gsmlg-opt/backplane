defmodule Backplane.Memory.Records.SyncConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Backplane.Memory.{Record, Records}
  alias Backplane.Repo
  alias Ecto.Adapters.SQL.Sandbox

  @start %{xid: 0, id: "00000000-0000-0000-0000-000000000000"}

  setup do
    host = "sync-test-" <> Ecto.UUID.generate()

    on_exit(fn ->
      unboxed(fn -> Repo.delete_all(from(r in Record, where: r.host_id == ^host)) end)
    end)

    %{host: host}
  end

  test "a later committed transaction cannot move a cursor past an unfinished write", %{
    host: host
  } do
    owner = self()

    first =
      task(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            {:ok, row} = Records.remember(note(host, "delayed"))
            send(owner, {:first_written, row})

            receive do
              :commit -> row
            after
              10_000 -> Repo.rollback(:test_timeout)
            end
          end)
        end)
      end)

    assert_receive {:first_written, delayed}
    {:ok, later} = unboxed(fn -> Records.remember(note(host, "committed first")) end)
    assert delayed.sync_xid < later.sync_xid
    assert [] = unboxed(fn -> Records.sync_page(host, @start, 10) end)

    send(first.pid, :commit)
    assert {:ok, _} = Task.await(first)

    assert [one] = unboxed(fn -> Records.sync_page(host, @start, 1) end)
    assert one.id == delayed.id
    assert [two] = unboxed(fn -> Records.sync_page(host, cursor(one), 1) end)
    assert two.id == later.id
  end

  test "a rolled back transaction releases the horizon without losing later changes", %{
    host: host
  } do
    owner = self()

    first =
      task(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            {:ok, _} = Records.remember(note(host, "rolled back"))
            send(owner, :first_written)

            receive do
              :rollback -> Repo.rollback(:intentional)
            after
              10_000 -> Repo.rollback(:test_timeout)
            end
          end)
        end)
      end)

    assert_receive :first_written
    {:ok, later} = unboxed(fn -> Records.remember(note(host, "retained")) end)
    assert [] = unboxed(fn -> Records.sync_page(host, @start, 10) end)
    send(first.pid, :rollback)
    assert {:error, :intentional} = Task.await(first)
    assert [%{id: id}] = unboxed(fn -> Records.sync_page(host, @start, 10) end)
    assert id == later.id
  end

  test "same-transaction rows paginate by id and logical updates are sent again", %{host: host} do
    {:ok, rows} =
      unboxed(fn ->
        Repo.transaction(fn ->
          for n <- 1..3 do
            {:ok, row} = Records.remember(note(host, "page #{n}"))
            row
          end
        end)
      end)

    [a, b, c] = Enum.sort_by(rows, & &1.id)
    assert [first] = unboxed(fn -> Records.sync_page(host, @start, 1) end)
    assert first.id == a.id

    assert Enum.map(unboxed(fn -> Records.sync_page(host, cursor(first), 2) end), & &1.id) == [
             b.id,
             c.id
           ]

    {:ok, gone} = unboxed(fn -> Records.forget(a.id, "removed") end)
    assert gone.sync_xid > c.sync_xid

    assert [%{id: id, status: "forgotten"}] =
             unboxed(fn -> Records.sync_page(host, cursor(c), 10) end)

    assert id == a.id
    assert [] = unboxed(fn -> Records.sync_page("other-host", @start, 10) end)
  end

  test "embedding-only backfill does not repeat a record in host pulls", %{host: host} do
    {:ok, row} = unboxed(fn -> Records.remember(note(host, "vector")) end)

    unboxed(fn ->
      Repo.update_all(from(r in Record, where: r.id == ^row.id),
        set: [embedding: Pgvector.new([0.5, 0.25]), embedding_key: "synthetic"]
      )
    end)

    assert [] = unboxed(fn -> Records.sync_page(host, cursor(row), 10) end)
    assert unboxed(fn -> Repo.get!(Record, row.id).sync_xid end) == row.sync_xid
  end

  test "future imported transaction ids require explicit rebase without mutating history", %{
    host: host
  } do
    {:ok, row} = unboxed(fn -> Records.remember(note(host, "restored")) end)
    future = 9_223_372_036_854_775_806

    unboxed(fn ->
      Repo.update_all(from(r in Record, where: r.id == ^row.id), set: [sync_xid: future])
    end)

    assert {:error, :sync_history_requires_rebase} =
             unboxed(fn -> Records.sync_page(host, @start, 10) end)

    assert unboxed(fn -> Repo.get!(Record, row.id).sync_xid end) == future

    unboxed(fn ->
      Repo.update_all(from(r in Record, where: r.id == ^row.id), set: [sync_xid: 0])
    end)

    assert {:error, :invalid_sync_cursor} =
             unboxed(fn -> Records.sync_page(host, %{xid: future, id: row.id}, 10) end)

    assert [%{id: id}] = unboxed(fn -> Records.sync_page(host, @start, 10) end)
    assert id == row.id
  end

  test "concurrent writes to an empty fact slot leave one active fact", %{host: host} do
    owner = self()

    attrs =
      note(host, "first")
      |> Map.merge(%{
        "kind" => "fact",
        "property" => "location",
        "subjects" => [%{"type" => "service", "key" => host}],
        "observed_at" => ~U[2026-12-01 00:00:00Z]
      })

    first =
      task(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            {:ok, row} = Records.remember(attrs)
            send(owner, {:first_written, row})

            receive do
              :commit -> row
            after
              10_000 -> Repo.rollback(:test_timeout)
            end
          end)
        end)
      end)

    assert_receive {:first_written, old}

    second =
      task(fn ->
        send(owner, :second_started)
        result = unboxed(fn -> Records.remember(Map.put(attrs, "content", "second")) end)
        send(owner, :second_finished)
        result
      end)

    assert_receive :second_started
    refute_receive :second_finished, 100
    send(first.pid, :commit)
    assert {:ok, _} = Task.await(first)
    assert {:ok, new} = Task.await(second)

    assert [%{id: id}] =
             unboxed(fn ->
               Repo.all(from(r in Record, where: r.host_id == ^host and r.status == "active"))
             end)

    assert id == new.id
    assert unboxed(fn -> Repo.get!(Record, old.id).superseded_by end) == new.id
  end

  defp note(host, content), do: %{"host_id" => host, "content" => content, "writer" => "user"}
  defp cursor(row), do: %{xid: row.sync_xid, id: row.id}
  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp task(fun) do
    task = Task.async(fun)
    pid = task.pid
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    task
  end
end
