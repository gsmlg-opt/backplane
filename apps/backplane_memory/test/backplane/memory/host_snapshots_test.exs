defmodule Backplane.Memory.HostSnapshotsTest do
  use Backplane.Memory.DataCase, async: false

  alias Backplane.Memory.Events.Store
  alias Backplane.Memory.HostSnapshots.Facts
  alias Backplane.Memory.Workers.HostSnapshotWorker
  alias Backplane.Memory.{HostSnapshots, Record, Records}

  defp legacy!(host, overrides \\ %{}) do
    item = %{"label" => "com.example.legacy"}

    payload = %{
      "collector" => "launchd",
      "unit" => "local",
      "complete" => true,
      "items" => [item]
    }

    {:ok, event} =
      Store.append(%{
        stream_id: "host_collector:#{host}",
        event_type: "host.snapshot.collected",
        host_id: host,
        agent_id: "host-collector",
        integration: "host_collector",
        payload: payload,
        occurred_at: DateTime.add(DateTime.utc_now(), -60)
      })

    [fact] = Facts.facts(host, "launchd", item)

    %Record{
      kind: "fact",
      writer: "host_collector",
      host_id: host,
      integration: "host_collector",
      agent_id: "host-collector",
      source_event_ids: [event.id],
      property: fact.property,
      subjects: fact.subjects,
      subject_keys: fact.subject_keys,
      content: fact.content,
      observed_at: event.occurred_at,
      request_key: "host_collector:#{event.id}:test"
    }
    |> struct!(overrides)
    |> repo().insert!()
  end

  test "the legacy writer is audit-only, including replacement and request key replays" do
    legacy = legacy!(Ecto.UUID.generate())
    {:ok, user} = Records.remember(%{"writer" => "user", "content" => "keep me"})

    for key <- [nil, legacy.request_key] do
      attrs = %{"writer" => "host_collector", "content" => "snapshot", "request_key" => key}
      assert {:error, cs} = Records.remember(attrs)
      assert %{writer: _} = errors_on(cs)
      assert {:error, _} = Records.replace(user.id, attrs)
    end

    assert {:error, _} =
             Records.replace(user.id, %{
               "writer" => "agent",
               "content" => "new",
               "request_key" => legacy.request_key
             })

    assert repo().get!(Record, user.id).status == "active"
    assert [^user] = Records.list()
    assert [^legacy] = Records.list(%{"writer" => "host_collector"})
    assert {:ok, %{record: ^legacy}} = Records.get(legacy.id)
    assert repo().aggregate(Record, :count) == 2
  end

  test "a legacy snapshot cannot supersede a late durable fact in the same slot" do
    legacy = legacy!(Ecto.UUID.generate())

    for writer <- ["agent", "memory_agent", "user"] do
      assert {:ok, record} =
               Records.remember(%{
                 "writer" => writer,
                 "host_id" => legacy.host_id,
                 "kind" => "fact",
                 "subjects" => legacy.subjects,
                 "property" => legacy.property,
                 "content" => "confirmed manually",
                 "observed_at" => DateTime.add(legacy.observed_at, -60)
               })

      assert record.status == "active"
    end

    assert [%{review: :conflict}] = HostSnapshots.preview(legacy.host_id)
    assert repo().get!(Record, legacy.id) == legacy
  end

  test "preview is bounded to one host, verifies evidence and leaves old data untouched" do
    host = Ecto.UUID.generate()
    legacy = legacy!(host)
    other = legacy!(Ecto.UUID.generate())
    missing = legacy!(host, %{source_event_ids: []})
    edited = legacy!(host, %{content: "manually changed"})
    mismatched = legacy!(host, %{source_event_ids: other.source_event_ids})
    forgotten = legacy!(host, %{status: "forgotten", forgotten_reason: "manual"})
    superseded = legacy!(host, %{status: "superseded"})

    counts = HostSnapshots.inventory(host)
    assert Enum.all?(counts, &(&1.host_id == host and &1.writer == "host_collector"))

    assert Map.new(counts, &{&1.status, &1.count}) == %{
             "active" => 4,
             "forgotten" => 1,
             "superseded" => 1
           }

    preview = HostSnapshots.preview(host)
    assert preview == HostSnapshots.preview(host)
    assert length(preview) == 4
    assert Enum.all?(preview, &(not Map.has_key?(&1, :content)))
    assert HostSnapshots.preview(host, hd(preview).id) == tl(preview)
    by_id = Map.new(preview, &{&1.id, &1.review})
    assert by_id[legacy.id] == :eligible

    for r <- [missing, edited, mismatched], do: assert(by_id[r.id] == :unverified)
    assert repo().get!(Record, legacy.id) == legacy
    assert {:ok, %{rows: [%{id: id}]}} = HostSnapshots.retire(preview)
    assert id == legacy.id

    for r <- [other, missing, edited, mismatched, forgotten, superseded] do
      assert repo().get!(Record, r.id) == r
    end
  end

  test "explicit retirement and restoration propagate via pull and are safe to repeat" do
    host = Ecto.UUID.generate()
    legacy = legacy!(host)
    cursor = Map.take(legacy, [:updated_at, :id])
    preview = HostSnapshots.preview(host)
    assert {:ok, receipt} = HostSnapshots.retire(preview)
    assert {:ok, %{rows: []}} = HostSnapshots.retire(preview)
    assert [%{status: "forgotten"} = gone] = Records.changed_since(host, cursor, 50)
    assert gone.forgotten_reason =~ receipt.batch

    assert {:ok, []} = HostSnapshots.restore(%{receipt | batch: Ecto.UUID.generate()})
    assert {:ok, [_]} = HostSnapshots.restore(receipt)
    assert {:ok, []} = HostSnapshots.restore(receipt)

    assert [%{status: "active", forgotten_at: nil, forgotten_reason: nil}] =
             Records.changed_since(host, Map.take(gone, [:updated_at, :id]), 50)

    assert Records.list(%{"host_id" => host}) == []
  end

  test "a displaced record is visible for review and never reactivated" do
    host = Ecto.UUID.generate()
    legacy = legacy!(host)
    {:ok, note} = Records.remember(%{"writer" => "user", "content" => "check this"})
    old = note |> change(status: "superseded", superseded_by: legacy.id) |> repo().update!()

    assert [%{review: :conflict, related: [%{id: id, writer: "user"}]}] =
             rows = HostSnapshots.preview(host)

    assert id == old.id
    assert {:ok, %{rows: []}} = HostSnapshots.retire(rows)
    assert {:ok, %{record: ^legacy, history: [^old]}} = Records.get(legacy.id)
  end

  test "a new same-slot record blocks retirement or restoration after review" do
    for stage <- [:retire, :restore] do
      host = Ecto.UUID.generate()
      legacy = legacy!(host)
      preview = HostSnapshots.preview(host)
      receipt = if stage == :restore, do: elem(HostSnapshots.retire(preview), 1)

      assert {:ok, user} =
               Records.remember(%{
                 "writer" => "user",
                 "host_id" => host,
                 "kind" => "fact",
                 "subjects" => legacy.subjects,
                 "property" => legacy.property,
                 "content" => "manually confirmed"
               })

      if stage == :restore do
        assert {:ok, []} = HostSnapshots.restore(receipt)
        assert repo().get!(Record, legacy.id).status == "forgotten"
      else
        assert {:ok, %{rows: []}} = HostSnapshots.retire(preview)
        assert repo().get!(Record, legacy.id) == legacy
      end

      assert repo().get!(Record, user.id) == user
    end
  end

  test "tied batch timestamps support reconnect and cursor resume without losing a row" do
    host = Ecto.UUID.generate()
    ids = for _ <- 1..5, do: legacy!(host).id
    [last | _] = Enum.reverse(Records.changed_since(host, nil, 50))
    cursor = Map.take(last, [:updated_at, :id])
    assert {:ok, receipt} = HostSnapshots.retire(HostSnapshots.preview(host))
    assert length(receipt.rows) == 5
    assert [_] = Enum.uniq_by(receipt.rows, & &1.updated_at)

    assert [_, second] = first_page = Records.changed_since(host, cursor, 2)

    assert [_, fourth] =
             second_page = Records.changed_since(host, Map.take(second, [:updated_at, :id]), 2)

    assert [last] =
             third_page = Records.changed_since(host, Map.take(fourth, [:updated_at, :id]), 2)

    assert [] = Records.changed_since(host, Map.take(last, [:updated_at, :id]), 2)
    rows = first_page ++ second_page ++ third_page
    assert Enum.all?(rows, &(&1.status == "forgotten"))
    assert Enum.map(rows, & &1.id) == Enum.sort(ids)
  end

  test "recheck preview versions and never undo a subsequent explicit forget" do
    host = Ecto.UUID.generate()
    legacy = legacy!(host)
    preview = HostSnapshots.preview(host)
    {:ok, changed} = legacy |> change(title: "edited") |> repo().update()
    assert {:ok, %{rows: []}} = HostSnapshots.retire(preview)
    assert repo().get!(Record, legacy.id) == changed

    assert {:ok, receipt} = HostSnapshots.retire(HostSnapshots.preview(host))
    assert {:ok, _} = Records.forget(legacy.id, "explicit operator decision")
    assert {:ok, []} = HostSnapshots.restore(receipt)
    assert repo().get!(Record, legacy.id).forgotten_reason == "explicit operator decision"

    [id] = legacy.source_event_ids
    assert :ok = HostSnapshotWorker.perform(%Styx.Job{args: %{"event_id" => id}})
    assert repo().get!(Record, legacy.id).status == "forgotten"
  end
end
